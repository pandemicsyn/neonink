import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class EditorViewModelsAndFormattingTests: XCTestCase {
    // MARK: - LF Normalization

    func testSourceNormalizerConvertsCRLFAndCRToLFWithoutMutatingPlainText() {
        let crlf = "# Title\r\n\"straight quotes\" -- ellipsis...\r\nLine 3\rLine 4"
        XCTAssertTrue(EditorSourceNormalizer.containsNonLFLineEndings(crlf))
        XCTAssertEqual(
            EditorSourceNormalizer.normalizeToLF(crlf),
            "# Title\n\"straight quotes\" -- ellipsis...\nLine 3\nLine 4"
        )

        let alreadyLF = "Plain LF\nwith trailing spaces   \nand emoji 🚀\n"
        XCTAssertFalse(EditorSourceNormalizer.containsNonLFLineEndings(alreadyLF))
        XCTAssertEqual(EditorSourceNormalizer.normalizeToLF(alreadyLF), alreadyLF)
    }

    func testConflictStateNormalizesDiskTextToLF() {
        let conflict = EditorConflictState(diskText: "A\r\nB\rC")
        XCTAssertEqual(conflict.diskText, "A\nB\nC")
    }

    // MARK: - Selection Clamping & Save Gating

    func testSelectionClampingSnapsUTF16SurrogatePairs() {
        let text = "A🚀B" // UTF-16: A(0), 🚀(1..2), B(3)
        let midEmoji = EditorSelection(location: 2, length: 0).clamped(to: text)
        XCTAssertEqual(midEmoji, EditorSelection(location: 1, length: 0))

        let outOfBounds = EditorSelection(location: 99, length: 20).clamped(to: text)
        XCTAssertEqual(outOfBounds, EditorSelection(location: 4, length: 0))

        let notFound = EditorSelection(NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(notFound, EditorSelection(location: 0, length: 0))
    }

    func testSelectionClampingPreservesCollapsedCaretInHigherOrderGraphemesAndExpandsNonEmptyRanges() {
        // Family ZWJ emoji: A(0), 👨‍👩‍👧‍👦(1..<12, 11 UTF-16 code units), B(12)
        let familyText = "A👨‍👩‍👧‍👦B"
        XCTAssertEqual((familyText as NSString).length, 13)
        for interiorOffset in 1..<12 {
            let clamped = EditorSelection(location: interiorOffset, length: 0).clamped(to: familyText)
            XCTAssertEqual(clamped, EditorSelection(location: 1, length: 0))
        }
        // Caret right after the grapheme stays collapsed at B(12).
        XCTAssertEqual(
            EditorSelection(location: 12, length: 0).clamped(to: familyText),
            EditorSelection(location: 12, length: 0)
        )
        // Non-empty range partially inside the ZWJ grapheme expands to avoid splitting it.
        XCTAssertEqual(
            EditorSelection(location: 3, length: 2).clamped(to: familyText),
            EditorSelection(location: 1, length: 11)
        )

        // Regional indicator flag: A(0), 🇺🇸(1..<5), B(5)
        let flagText = "A🇺🇸B"
        XCTAssertEqual(
            EditorSelection(location: 3, length: 0).clamped(to: flagText),
            EditorSelection(location: 1, length: 0)
        )

        // Skin-tone modifier emoji: A(0), 👍🏽(1..<5), B(5)
        let skinToneText = "A👍🏽B"
        XCTAssertEqual(
            EditorSelection(location: 3, length: 0).clamped(to: skinToneText),
            EditorSelection(location: 1, length: 0)
        )

        // Combining acute accent: A(0), e(1), \u{0301}(2), B(3)
        let combiningText = "Ae\u{0301}B"
        XCTAssertEqual(
            EditorSelection(location: 2, length: 0).clamped(to: combiningText),
            EditorSelection(location: 1, length: 0)
        )
    }

    func testZeroLengthInsertionAndFormattingInsideGraphemeDoNotClobber() throws {
        let familyText = "A👨‍👩‍👧‍👦B"

        // Zero-length EditorTextEdit targeting the interior of a ZWJ grapheme inserts cleanly before it.
        let insertEdit = EditorTextEdit(
            replacementRange: NSRange(location: 5, length: 0),
            replacementText: "Hi ",
            resultingSelection: NSRange(location: 4, length: 0),
            actionName: "Insert"
        )
        XCTAssertEqual(insertEdit.applying(to: familyText), "AHi 👨‍👩‍👧‍👦B")

        // Bold at a collapsed mid-grapheme caret inserts empty markers before the grapheme instead of wrapping it.
        let boldEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .bold,
                in: familyText,
                selection: NSRange(location: 6, length: 0)
            )
        )
        XCTAssertEqual(boldEdit.replacementRange, NSRange(location: 1, length: 0))
        XCTAssertEqual(boldEdit.applying(to: familyText), "A****👨‍👩‍👧‍👦B")
        XCTAssertEqual(boldEdit.resultingSelection, NSRange(location: 3, length: 0))

        // Metrics with a mid-emoji collapsed caret report zero selected characters.
        let metrics = EditorDocumentMetrics.compute(
            text: "A🚀B",
            selection: EditorSelection(location: 2, length: 0)
        )
        XCTAssertEqual(metrics.selectedCharacterCount, 0)
        XCTAssertEqual(metrics.column, 2)
    }

    func testStandardSaveIsNeverEnabledDuringConflictOrSaving() {
        var state = EditorPaneState(
            documentID: "doc-1",
            documentTitle: "Plan.md",
            saveState: .dirty,
            canSave: true
        )
        XCTAssertTrue(state.isStandardSaveEnabled)

        state.saveState = .saving
        XCTAssertFalse(state.isStandardSaveEnabled)

        state.saveState = .conflict
        state.conflict = EditorConflictState(diskText: "# Updated on disk\n")
        XCTAssertFalse(state.isStandardSaveEnabled)
    }

    // MARK: - Keyboard Shortcut Matching

    func testShortcutMatcherMapsEditorShortcutsWithoutStealingQuickOpen() {
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "s", keyCode: 1, modifiers: [.command]),
            .save
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "\r", keyCode: 36, modifiers: [.command]),
            .returnToReader
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "\u{03}", keyCode: 76, modifiers: [.command]),
            .returnToReader
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "b", keyCode: 11, modifiers: [.command]),
            .format(.bold)
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "i", keyCode: 34, modifiers: [.command]),
            .format(.italic)
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "e", keyCode: 14, modifiers: [.command]),
            .format(.inlineCode)
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "k", keyCode: 40, modifiers: [.command, .shift]),
            .format(.link)
        )
        // Cmd+K stays free for Quick Open.
        XCTAssertNil(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "k", keyCode: 40, modifiers: [.command])
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "2", keyCode: 19, modifiers: [.command, .option]),
            .format(.heading(level: 2))
        )
        // Non-US layout Option+digit fallback via hardware keyCode
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "™", keyCode: 19, modifiers: [.command, .option]),
            .format(.heading(level: 2))
        )
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "0", keyCode: 29, modifiers: [.command, .option]),
            .format(.clearHeading)
        )
    }

    // MARK: - Markdown Formatting Engine

    func testBoldWrapsUnwrapsSurroundingAndTogglesEmptyCaret() throws {
        let source = "Check rollback plan"
        let selection = NSRange(location: 6, length: 8) // "rollback"

        let wrap = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .bold, in: source, selection: selection))
        let bolded = wrap.applying(to: source)
        XCTAssertEqual(bolded, "Check **rollback** plan")
        XCTAssertEqual(wrap.resultingSelection, NSRange(location: 8, length: 8))
        XCTAssertEqual(wrap.actionName, "Bold")

        // Pressing bold again with inner selection unwraps cleanly.
        let unwrapSurrounding = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .bold, in: bolded, selection: wrap.resultingSelection)
        )
        XCTAssertEqual(unwrapSurrounding.applying(to: bolded), source)
        XCTAssertEqual(unwrapSurrounding.resultingSelection, selection)

        // Selecting including markers also unwraps cleanly.
        let unwrapSelf = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .bold, in: bolded, selection: NSRange(location: 6, length: 12))
        )
        XCTAssertEqual(unwrapSelf.applying(to: bolded), source)
        XCTAssertEqual(unwrapSelf.resultingSelection, selection)

        // Empty caret inserts pair, then toggles pair back off.
        let insertEmpty = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .bold, in: "Hi ", selection: NSRange(location: 3, length: 0))
        )
        let withEmptyPair = insertEmpty.applying(to: "Hi ")
        XCTAssertEqual(withEmptyPair, "Hi ****")
        XCTAssertEqual(insertEmpty.resultingSelection, NSRange(location: 5, length: 0))

        let removeEmpty = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .bold,
                in: withEmptyPair,
                selection: insertEmpty.resultingSelection
            )
        )
        XCTAssertEqual(removeEmpty.applying(to: withEmptyPair), "Hi ")
        XCTAssertEqual(removeEmpty.resultingSelection, NSRange(location: 3, length: 0))
    }

    func testItalicDistinguishesBoldAndHandlesBoldItalic() throws {
        let bolded = "**plan**"
        // Selection on "plan" inside **plan** should add italic -> ***plan***
        let addItalic = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .italic, in: bolded, selection: NSRange(location: 2, length: 4))
        )
        let boldItalic = addItalic.applying(to: bolded)
        XCTAssertEqual(boldItalic, "***plan***")
        XCTAssertEqual(addItalic.resultingSelection, NSRange(location: 3, length: 4))

        // Toggling italic again inside ***plan*** unwraps only the single italic star -> **plan**
        let removeItalic = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .italic,
                in: boldItalic,
                selection: addItalic.resultingSelection
            )
        )
        XCTAssertEqual(removeItalic.applying(to: boldItalic), bolded)
        XCTAssertEqual(removeItalic.resultingSelection, NSRange(location: 2, length: 4))
    }

    func testInlineCodeWrapsUnwrapsAndIgnoresCodeFences() throws {
        let source = "Run swift test"
        let wrap = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .inlineCode,
                in: source,
                selection: NSRange(location: 4, length: 10)
            )
        )
        let wrapped = wrap.applying(to: source)
        XCTAssertEqual(wrapped, "Run `swift test`")
        XCTAssertEqual(wrap.resultingSelection, NSRange(location: 5, length: 10))

        let unwrap = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: wrapped, selection: wrap.resultingSelection)
        )
        XCTAssertEqual(unwrap.applying(to: wrapped), source)

        // Selecting a fenced block wraps instead of corrupting the fence markers.
        let fence = "```swift```"
        let fenceEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .inlineCode,
                in: fence,
                selection: NSRange(location: 0, length: (fence as NSString).length)
            )
        )
        XCTAssertEqual(fenceEdit.applying(to: fence), "`\(fence)`")
    }

    func testLinkHandlesTextURLAndEmptySelection() throws {
        let textEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .link,
                in: "Read migration plan",
                selection: NSRange(location: 5, length: 14)
            )
        )
        XCTAssertEqual(textEdit.applying(to: "Read migration plan"), "Read [migration plan](url)")
        XCTAssertEqual(textEdit.resultingSelection, NSRange(location: 22, length: 3))

        let urlSource = "See https://example.com/plan"
        let urlEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .link,
                in: urlSource,
                selection: NSRange(location: 4, length: 24)
            )
        )
        XCTAssertEqual(urlEdit.applying(to: urlSource), "See [link](https://example.com/plan)")
        XCTAssertEqual(urlEdit.resultingSelection, NSRange(location: 5, length: 4))

        let emptyEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .link, in: "Note: ", selection: NSRange(location: 6, length: 0))
        )
        XCTAssertEqual(emptyEdit.applying(to: "Note: "), "Note: [](url)")
        XCTAssertEqual(emptyEdit.resultingSelection, NSRange(location: 7, length: 0))
    }

    func testHeadingAddsReplacesTogglesOffAndClearsAcrossLines() throws {
        let source = "Rollback Steps\nVerify backups"
        let h2Edit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .heading(level: 2),
                in: source,
                selection: NSRange(location: 8, length: 0)
            )
        )
        let withH2 = h2Edit.applying(to: source)
        XCTAssertEqual(withH2, "## Rollback Steps\nVerify backups")
        XCTAssertEqual(h2Edit.resultingSelection, NSRange(location: 11, length: 0))

        // Changing H2 -> H3 replaces prefix cleanly.
        let h3Edit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .heading(level: 3),
                in: withH2,
                selection: h2Edit.resultingSelection
            )
        )
        let withH3 = h3Edit.applying(to: withH2)
        XCTAssertEqual(withH3, "### Rollback Steps\nVerify backups")
        XCTAssertEqual(h3Edit.resultingSelection, NSRange(location: 12, length: 0))

        // Applying H3 again toggles heading off.
        let toggleOff = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .heading(level: 3),
                in: withH3,
                selection: h3Edit.resultingSelection
            )
        )
        XCTAssertEqual(toggleOff.applying(to: withH3), source)
        XCTAssertEqual(toggleOff.resultingSelection, NSRange(location: 8, length: 0))

        // Clear heading removes any level and returns nil when already plain.
        let clearEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .clearHeading,
                in: withH2,
                selection: NSRange(location: 5, length: 0)
            )
        )
        XCTAssertEqual(clearEdit.applying(to: withH2), source)
        XCTAssertNil(
            EditorMarkdownFormatter.makeEdit(
                command: .clearHeading,
                in: source,
                selection: NSRange(location: 0, length: 0)
            )
        )
    }

    // MARK: - Conflict Hunk Merging

    func testConflictMergerAppliesSingleDiskHunkPreservingOtherDraftEdits() {
        let draft = [
            "# Migration Plan",
            "",
            "Draft intro stays untouched.",
            "",
            "Alpha",
            "Beta",
            "Gamma",
            "Delta",
            "Epsilon",
            "",
            "Draft rollback note."
        ].joined(separator: "\n")

        let disk = [
            "# Migration Plan",
            "",
            "Disk intro changed.",
            "",
            "Alpha",
            "Beta",
            "Gamma",
            "Delta",
            "Epsilon",
            "",
            "Disk rollback steps verified."
        ].joined(separator: "\n")

        let diff = DocumentDiffEngine.diff(
            prior: draft,
            current: disk,
            format: .markdown,
            limits: DocumentDiffLimits(contextLines: 1)
        )
        XCTAssertEqual(diff.hunks.count, 2)

        // Merge ONLY the second hunk (rollback section) from disk into draft.
        let secondHunk = diff.hunks[1]
        XCTAssertEqual(EditorConflictMerger.diskCopyText(for: secondHunk), "Disk rollback steps verified.")

        let merged = EditorConflictMerger.applyDiskHunk(secondHunk, toDraft: draft, diskText: disk)
        XCTAssertTrue(merged.contains("Draft intro stays untouched."))
        XCTAssertTrue(merged.contains("Disk rollback steps verified."))
        XCTAssertFalse(merged.contains("Disk intro changed."))
    }

    func testConflictMergerHandlesEmptyDraftInsertion() throws {
        let draft = ""
        let disk = "# Fresh Disk Content\nSecond line\n"
        let diff = DocumentDiffEngine.diff(prior: draft, current: disk, format: .markdown)
        let firstHunk = try XCTUnwrap(diff.hunks.first)
        let merged = EditorConflictMerger.applyDiskHunk(firstHunk, toDraft: draft, diskText: disk)
        XCTAssertEqual(merged, disk)
    }

    // MARK: - Document Metrics

    func testDocumentMetricsComputesLineColumnAndEmojiSelection() {
        let text = "Line 1\nHi 🚀 there\nLine 3"
        // Caret after "Hi 🚀 " -> UTF-16 offset: "Line 1\n"(7) + "Hi "(3) + "🚀"(2) + " "(1) = 13
        let metrics = EditorDocumentMetrics.compute(
            text: text,
            selection: EditorSelection(location: 13, length: 5) // "there"
        )
        XCTAssertEqual(metrics.line, 2)
        XCTAssertEqual(metrics.column, 6) // H(1) i(2) ' '(3) 🚀(4) ' '(5) -> col 6
        XCTAssertEqual(metrics.lineCount, 3)
        XCTAssertEqual(metrics.selectedCharacterCount, 5)
    }
}
