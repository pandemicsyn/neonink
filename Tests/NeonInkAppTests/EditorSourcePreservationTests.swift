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
            let disk = "\(context)\nDisk\n\(context)\(ending)"
            let diff = DocumentDiffEngine.diff(
                prior: draft, current: disk, format: .markdown, limits: DocumentDiffLimits(contextLines: 1)
            )
            let snapshot = EditorConflictDiffSnapshot(
                inputPair: .init(draftText: draft, diskText: disk), result: diff
            )
            let hunk = try XCTUnwrap(diff.hunks.first)
            XCTAssertEqual(hunk.lines.map(\.kind), [.context, .removed, .added, .context])
            let merged = try XCTUnwrap(
                EditorConflictMerger.applyDiskHunk(hunk, from: snapshot, toDraft: draft, diskText: disk)
            )
            XCTAssertEqual(Data(merged.utf8), Data("\(context)\nDisk\n\(context)".utf8))
        }
    }

    func testMergeKeepsInteriorContextAndAdoptsChangedFinalLineEnding() throws {
        let draft = "Top\ncafe\u{301}\nBottom"
        let disk = "Changed\ncafe\u{301}\nEnd\n"
        let diff = DocumentDiffEngine.diff(prior: draft, current: disk, format: .markdown)
        let snapshot = EditorConflictDiffSnapshot(inputPair: .init(draftText: draft, diskText: disk), result: diff)
        let hunk = try XCTUnwrap(diff.hunks.first)
        XCTAssertEqual(hunk.lines.map(\.kind), [.removed, .added, .context, .removed, .added])
        let merged = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(hunk, from: snapshot, toDraft: draft, diskText: disk)
        )
        XCTAssertEqual(Data(merged.utf8), Data("Changed\ncafe\u{301}\nEnd\n".utf8))
    }

    func testMergeAdoptsSavedUnicodeSpellingForChangedLines() throws {
        for (draft, disk) in [
            ("cafe\u{301}\nLocal\ncafe\u{301}", "café\nDisk\ncafé"),
            ("cafe\u{301}\nLocal\ncafe\u{301}", "café\nDisk\ncafé\n"),
            ("Top\ncafe\u{301}\nBottom", "Changed\ncafé\nEnd\n")
        ] {
            let diff = DocumentDiffEngine.diff(prior: draft, current: disk, format: .markdown)
            let snapshot = EditorConflictDiffSnapshot(
                inputPair: .init(draftText: draft, diskText: disk), result: diff
            )
            let hunk = try XCTUnwrap(diff.hunks.first)
            XCTAssertEqual(hunk.lines.map(\.kind), [.removed, .removed, .removed, .added, .added, .added])
            let merged = try XCTUnwrap(
                EditorConflictMerger.applyDiskHunk(hunk, from: snapshot, toDraft: draft, diskText: disk)
            )
            XCTAssertEqual(Data(merged.utf8), Data(disk.utf8))
        }
    }

    func testFirstSaveKeepsAdjacentLineBreaksDistinct() throws {
        for (original, edited, expected) in [
            ("a\rb\nc\n", "a\n\nc\n", "a\r\r\nc\n"),
            ("a\nb\nc\n", "a\n\nc\n", "a\n\nc\n"),
            ("a\rb\rc\r", "a\n\nc\n", "a\r\rc\r"),
            ("a\r\nb\r\nc\r\n", "a\n\nc\n", "a\r\n\r\nc\r\n"),
            ("a\rdelete\n\nc\n", "a\n\nc\n", "a\r\r\nc\n"),
            ("a\rb\nc\n", "a\n\nb\nc\n", "a\r\r\nb\nc\n"),
            ("a\rb\nc\nd\n", "a\n\n\nd\n", "a\r\r\n\nd\n")
        ] {
            let raw = Data(original.utf8)
            let base = try XCTUnwrap(SourceTextCodec.decode(raw))
            let saved = SourceTextCodec.encode(
                editedText: edited, baseEditorText: base.editorText, baseRawData: raw, profile: base.profile
            )
            XCTAssertEqual(saved, Data(expected.utf8))
            XCTAssertEqual(SourceTextCodec.decode(saved)?.editorText, edited)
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
            XCTAssertEqual(ambiguous.remap(selection), EditorSelection(location: 2))
            XCTAssertEqual(ambiguous.offset(3), 3)
            XCTAssertEqual(ambiguous.remap(EditorSelection(location: 3)), EditorSelection(location: 3))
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

    func testSharedPrefixDeletionKeepsSelectedLine() {
        for (old, updated, text) in [
            ("- First\n- Second\n", "- Second\n", "- Second"),
            ("Line 3 🌊\nLine 2 🐚\nLine 3 🌊\n", "Line 3 🌊\nLine 3 🌊\n", "Line 3 🌊")
        ] {
            let selected = EditorSelection((old as NSString).range(of: text, options: .backwards))
            let expected = (updated as NSString).range(of: text, options: .backwards)
            XCTAssertEqual(EditorSourceChange(from: old, to: updated).remap(selected).nsRange, expected)
        }
    }

    func testCaretRequiresAWholeParagraphMatch() {
        for (old, updated) in [("A\nbar\nB", "D\nsidebar\nC"), ("A\nbar", "D\nbarricade\nE")] {
            let change = EditorSourceChange(from: old, to: updated)
            XCTAssertEqual(change.offset(2), 2)
            XCTAssertEqual(change.remap(EditorSelection(location: 2)), EditorSelection(location: 2))
        }
    }

    func testDisjointEditsPreserveParagraphContextOrCollapseLocally() {
        let middle = String(repeating: "text ", count: 400)
        let old = "Title v1\n\(middle)\nThe fox and the fox.\nremove dog\nFooter v1"
        let updated = "Heading v2\n\(middle)\nThe fox and the fox.\nremove cat\nFooter v2"
        let change = EditorSourceChange(from: old, to: updated)
        let repeated = EditorSelection((old as NSString).range(of: "fox"))
        XCTAssertEqual(change.remap(repeated).nsRange, (updated as NSString).range(of: "fox"))
        let deleted = EditorSelection((old as NSString).range(of: "dog"))
        XCTAssertEqual(change.remap(deleted), EditorSelection(location: deleted.location))
    }

    func testReloadRespectsComposedCharacterBoundaries() {
        XCTAssertEqual(EditorSourceChange(from: "abcde", to: "a🌊de").offset(2), 1)
        XCTAssertEqual(EditorSourceChange(from: "ab", to: "e\u{301}").offset(1), 0)
        let split = EditorSourceChange(from: "A🌊B", to: "Long🌊C")
        XCTAssertEqual(split.remap(EditorSelection(location: 2, length: 1)), EditorSelection(location: 4, length: 2))
        for (original, extended) in [("cafe", "cafe\u{301}"), ("👍", "👍🏻")] {
            let change = EditorSourceChange(from: "A\n\(original)\nB", to: "D\n\(extended)\nC")
            let selected = EditorSelection(location: 2, length: original.utf16.count)
            XCTAssertEqual(change.remap(selected), EditorSelection(location: 2))
        }
    }

    func testLargeReloadSkipsSearchWithoutGuessingFromPartialWindow() {
        let huge = String(repeating: "x", count: 70_000)
        let change = EditorSourceChange(from: "A\nfox\n\(huge)B", to: "Longer\nfox\n\(huge)C")
        XCTAssertEqual(change.remap(EditorSelection(location: 2, length: 3)), EditorSelection(location: 2))
        XCTAssertEqual(change.offset(3), 3)
        let paragraph = String(repeating: "y", count: 5_000)
        let longLine = EditorSourceChange(from: "A\n\(paragraph)\nB", to: "Longer\n\(paragraph)\nC")
        XCTAssertEqual(longLine.remap(EditorSelection(location: 2, length: 5_000)), EditorSelection(location: 2))
    }
}
