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

    func testDeletedSelectionDoesNotJumpToAnotherOccurrence() {
        let old = "keep fox\nremove fox\n"
        let selection = EditorSelection(location: 16, length: 3)
        for updated in ["keep fox\nremove \n", "keep fox\nremove cat\n", "keep fox\nremove cats changed\n"] {
            XCTAssertEqual(EditorSourceChange(from: old, to: updated).remap(selection), EditorSelection(location: 16))
        }
        XCTAssertEqual(EditorSourceChange(from: old, to: old).remap(selection), selection)
        XCTAssertEqual(EditorSourceChange(from: old, to: "").remap(selection), EditorSelection())
    }

    func testPartialDeletionKeepsOnlySurvivingSelection() {
        let change = EditorSourceChange(from: "abcDEFghi", to: "abcXghi")
        XCTAssertEqual(change.remap(EditorSelection(location: 1, length: 4)), EditorSelection(location: 1, length: 2))
        XCTAssertEqual(change.remap(EditorSelection(location: 4, length: 4)), EditorSelection(location: 4, length: 2))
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
}
