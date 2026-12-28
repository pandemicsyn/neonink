import AppKit
import Foundation
import MarkdownKit
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class EditorViewModelsAndFormattingTests: XCTestCase {
    func testEditorStatusAnnouncesFailureAndVisibleFileFormat() {
        var pane = EditorPaneState(documentID: "A.md", documentTitle: "A", isEditable: false,
                                   savesAutomatically: true, saveState: .failed("File removed."))
        XCTAssertEqual(pane.autosaveStatus.label, "Save failed")
        XCTAssertEqual(pane.autosaveStatus.spoken, "Save failed")
        XCTAssertEqual(pane.autosaveStatus.help, "File removed.")
        pane.saveState = .dirty
        XCTAssertEqual(pane.autosaveStatus.label, "Saving…")
        pane.saveState = .clean
        XCTAssertEqual(pane.autosaveStatus.label, "Saved")
        let metrics = EditorCursorMetrics(line: 3, column: 2, selectedCharacterCount: 4)
        pane.lineEndingDisplayLabel = "BOM · CRLF"
        XCTAssertEqual(pane.spokenPosition(metrics), "Line 3, Column 2, 4 characters selected, BOM · CRLF")
        pane.lineEndingDisplayLabel = "LF"
        XCTAssertEqual(pane.spokenPosition(metrics), "Line 3, Column 2, 4 characters selected")
    }

    func testEditorBannerKeepsDistinctWarningsAndSuppressesOnlyVisibleDuplicates() {
        var pane = EditorPaneState(documentID: "A.md", documentTitle: "A", statusMessage: "Changed again.")
        pane.conflict = .init(diskText: "disk", reason: "Changed again.")
        XCTAssertNil(pane.statusBannerMessage)
        pane.conflict = nil
        XCTAssertEqual(pane.statusBannerMessage, "Changed again.")
        pane.draftRecovery = .init(summary: "Changed again.", canRecover: false, canDiscard: false)
        XCTAssertNil(pane.statusBannerMessage)
        pane.statusMessage = "Couldn’t store the draft."
        XCTAssertEqual(pane.statusBannerMessage, pane.statusMessage)
    }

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
        let emojiText = "A🚀B"
        let emojiIndex = EditorLineIndex(text: emojiText)
        let metrics = emojiIndex.cursorMetrics(
            in: emojiText,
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

    func testEmphasisOnlyRemovesOneCompleteWrapper() throws {
        for (command, marker) in [(EditorMarkdownCommand.bold, "**"), (.italic, "*")] {
            let separate = marker + "one" + marker + " and " + marker + "two" + marker
            for inset in [0, marker.count] {
                let range = NSRange(location: inset, length: separate.utf16.count - 2 * inset)
                let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: command, in: separate, selection: range))
                XCTAssertEqual(edit.replacementRange, range)
                XCTAssertEqual(edit.replacementText, marker + (separate as NSString).substring(with: range) + marker)
            }
            for content in ["plan", #"one \* two"#] {
                let source = marker + content + marker
                let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: command, in: source, selection: NSRange(source.startIndex..., in: source)))
                XCTAssertEqual(edit.applying(to: source), content)
            }
        }
        let combined = "***plan***"
        let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .italic, in: combined, selection: NSRange(combined.startIndex..., in: combined)))
        XCTAssertEqual(edit.applying(to: combined), "**plan**")
    }

    func testToggleDoesNotConsumeKeycapOrEscapedMarker() throws {
        for source in ["*x*️⃣", #"\*x*"#] {
            let range = (source as NSString).range(of: "x")
            let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .italic, in: source, selection: range))
            XCTAssertEqual(edit.replacementRange, range)
            XCTAssertEqual(edit.applying(to: source), source.replacingOccurrences(of: "x", with: "*x*"))
        }
    }

    func testInlineCodeChoosesLongerDelimitersAndTogglesBothSelections() throws {
        for content in ["xyz", "a`b", "a``b", "`start", "end`", "😀`b``c", "`", "foo\nbar", "a``b\nc", "foo\na``b",
                        "```", "````", "```a``b``` and ```c``d```"] {
            let selection = NSRange(content.startIndex..., in: content)
            let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: content, selection: selection))
            let wrapped = edit.applying(to: content)
            guard case .parsed(let document, _) = MarkdownParser().parseOutcome(wrapped) else { return XCTFail(wrapped) }
            let paragraph = try XCTUnwrap(document.children.first)
            XCTAssertEqual(paragraph.children.count, 1)
            XCTAssertEqual((paragraph.children.first as? InlineCodeNode)?.code, content.replacingOccurrences(of: "\n", with: " "))
            XCTAssertEqual((wrapped as NSString).substring(with: edit.resultingSelection), content)
            for range in [edit.resultingSelection, NSRange(wrapped.startIndex..., in: wrapped)] {
                let undo = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: wrapped, selection: range))
                XCTAssertEqual(undo.applying(to: wrapped), content)
                XCTAssertEqual(undo.resultingSelection, selection)
            }
        }
    }

    func testMultilineCodeUsesItsLinePrefixWhenToggling() throws {
        let noDelimiter = "foo\na`b``c"
        XCTAssertNil(EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: noDelimiter, selection: NSRange(noDelimiter.startIndex..., in: noDelimiter)))
        let source = "See foo\na``b"
        let range = (source as NSString).range(of: "foo\na``b")
        let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: source, selection: range))
        let wrapped = edit.applying(to: source)
        XCTAssertEqual(wrapped, "See ```foo\na``b```")
        guard case .parsed(let document, _) = MarkdownParser().parseOutcome(wrapped) else { return XCTFail(wrapped) }
        XCTAssertEqual((document.children.first?.children.last as? InlineCodeNode)?.code, "foo a``b")
        for selection in [edit.resultingSelection, (wrapped as NSString).range(of: "```foo\na``b```")] {
            let undo = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: wrapped, selection: selection))
            XCTAssertEqual(undo.applying(to: wrapped), source)
            XCTAssertEqual(undo.resultingSelection, range)
        }
    }

    func testInlineCodeDoesNotStripPartialRunsOrFences() throws {
        for content in ["`", "`a"] {
            let source = "``` " + content + " ```"
            let selection = NSRange(location: 4, length: content.utf16.count)
            let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: source, selection: selection))
            XCTAssertEqual(edit.applying(to: source), content)
        }
        for (source, selection) in [("``` ` ``", NSRange(location: 4, length: 1)),
                                    ("``a``", NSRange(location: 1, length: 3)),
                                    ("`a` and `b`", NSRange(location: 0, length: 11)),
                                    ("```\na``b\n```", NSRange(location: 0, length: 12))] {
            let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: source, selection: selection))
            XCTAssertEqual(edit.replacementRange, selection)
            XCTAssertEqual((edit.applying(to: source) as NSString).substring(with: edit.resultingSelection), (source as NSString).substring(with: selection))
        }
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

        // A real block keeps both fences, its body and the paragraph after it.
        let block = "```swift\nlet x = 1\n```"
        let blockSource = block + "\n\nAfter.\n"
        let blockEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .inlineCode,
                in: blockSource,
                selection: NSRange(location: 0, length: (block as NSString).length)
            )
        )
        let blockResult = blockEdit.applying(to: blockSource)
        XCTAssertEqual(blockResult, "````swift\nlet x = 1\n````\n\nAfter.\n")
        XCTAssertEqual((blockResult as NSString).substring(with: blockEdit.resultingSelection), block)
        for source in [blockSource, blockResult] {
            let parsed = try XCTUnwrap(DocumentLoader.preview(source, path: "Note.md", in: nil).parsedDocument)
            XCTAssertEqual(parsed.children.count, 2)
            XCTAssertEqual((parsed.children.first as? CodeBlockNode)?.code, "let x = 1\n")
            let last = try XCTUnwrap(parsed.children.last)
            XCTAssertEqual(DocumentLoader.flattenPlainText(last), "After.")
        }
    }

    func testLinkInsertionPreservesParsedDestinationsAndLabels() throws {
        for value in ["https://example.com/ab", "https://example.com/a)b", "https://example.com/a(b",
                      "https://example.com/a)b>c", "https://example.com/a(b<c", "https://example.com/a)b\\",
                      "A] B", "😀 [open", "A [B] C", #"A\] B"#] {
            let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .link, in: value, selection: NSRange(value.startIndex..., in: value)))
            let text = edit.applying(to: value)
            guard case .parsed(let document, _) = MarkdownParser().parseOutcome(text) else { return XCTFail(text) }
            let paragraph = try XCTUnwrap(document.children.first)
            XCTAssertEqual(paragraph.children.count, 1, text)
            let link = try XCTUnwrap(paragraph.children.first as? LinkNode, text)
            let url = value.hasPrefix("https:")
            XCTAssertEqual(link.destination, url ? value : "url")
            XCTAssertEqual((text as NSString).substring(with: edit.resultingSelection), url ? "link" : "url")
            if !url { XCTAssertEqual(DocumentLoader.flattenPlainText(link), value.replacingOccurrences(of: #"\"#, with: "")) }
            if value == "A [B] C" || value == #"A\] B"# { XCTAssertEqual(text, "[\(value)](url)") }
        }
    }

    func testLinkLabelsKeepCodeBracketsLiteral() throws {
        for (label, expected) in [("Use `a]` here", "Use a] here"), ("😀 ``[`x`` and ]", "😀 [`x and ]"),
                                  ("See %%`a]`%%", "See %%a]%%"), ("Cost $1 + `a]` + 2$", "Cost $1 + a] + 2$"),
                                  ("See %%`a]`%% and ]", "See %%a]%% and ]")] {
            let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: .link, in: label, selection: NSRange(label.startIndex..., in: label)))
            let source = edit.applying(to: label)
            guard case .parsed(let document, _) = MarkdownParser(plugins: []).parseOutcome(source) else { return XCTFail(source) }
            let link = try XCTUnwrap(document.children.first?.children.first as? LinkNode)
            XCTAssertEqual(DocumentLoader.flattenPlainText(link), expected)
            XCTAssertEqual(link.destination, "url")
            XCTAssertEqual((source as NSString).substring(with: edit.resultingSelection), "url")
        }
    }

    func testClearingHeadingRemovesOnlyClosingSyntaxAndMapsSelections() throws {
        for command in [EditorMarkdownCommand.clearHeading, .heading(level: 2)] {
            let source = "## Plan ## \r\n## C#\r\n## End \\#"
            let edit = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: command, in: source, selection: NSRange(source.startIndex..., in: source)))
            let result = edit.applying(to: source)
            XCTAssertEqual(result, "Plan\r\nC#\r\nEnd \\#")
            XCTAssertEqual(edit.resultingSelection, NSRange(result.startIndex..., in: result))
            for location in [7, 9, 11] {
                let caret = try XCTUnwrap(EditorMarkdownFormatter.makeEdit(command: command, in: source, selection: NSRange(location: location, length: 0)))
                XCTAssertEqual(caret.resultingSelection, NSRange(location: 4, length: 0))
            }
        }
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

    func testLinkAndInlineWrappersKeepTrailingNewlinesAndOuterWhitespaceOutsideMarkers() throws {
        // 1. Triple-click on a URL line includes trailing '\n'
        let urlLineSource = "https://example.com/plan\nNext line"
        let urlLineSelection = NSRange(location: 0, length: 25) // "https://example.com/plan\n"
        let urlLineEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .link, in: urlLineSource, selection: urlLineSelection)
        )
        XCTAssertEqual(urlLineEdit.replacementRange, NSRange(location: 0, length: 24))
        XCTAssertEqual(urlLineEdit.applying(to: urlLineSource), "[link](https://example.com/plan)\nNext line")
        XCTAssertEqual(urlLineEdit.resultingSelection, NSRange(location: 1, length: 4))

        // 2. URL selection with leading/trailing spaces and trailing newline
        let paddedURLSource = "  https://example.com/plan  \nNext"
        let paddedURLEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .link,
                in: paddedURLSource,
                selection: NSRange(location: 0, length: 29)
            )
        )
        XCTAssertEqual(paddedURLEdit.replacementRange, NSRange(location: 2, length: 24))
        XCTAssertEqual(paddedURLEdit.applying(to: paddedURLSource), "  [link](https://example.com/plan)  \nNext")
        XCTAssertEqual(paddedURLEdit.resultingSelection, NSRange(location: 3, length: 4))

        // 3. Non-URL triple-click line and padded text for Link
        let textLineSource = "Read migration plan\nNext line"
        let textLineEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .link,
                in: textLineSource,
                selection: NSRange(location: 0, length: 20)
            )
        )
        XCTAssertEqual(textLineEdit.replacementRange, NSRange(location: 0, length: 19))
        XCTAssertEqual(textLineEdit.applying(to: textLineSource), "[Read migration plan](url)\nNext line")
        XCTAssertEqual(textLineEdit.resultingSelection, NSRange(location: 22, length: 3))

        let paddedTextSource = "Read  migration plan  \nNext"
        let paddedTextEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .link,
                in: paddedTextSource,
                selection: NSRange(location: 4, length: 19)
            )
        )
        XCTAssertEqual(paddedTextEdit.replacementRange, NSRange(location: 6, length: 14))
        XCTAssertEqual(paddedTextEdit.applying(to: paddedTextSource), "Read  [migration plan](url)  \nNext")
        XCTAssertEqual(paddedTextEdit.resultingSelection, NSRange(location: 23, length: 3))

        // 4. Triple-click line for Bold, Italic, and Inline Code keeps '\n' outside markers and toggles cleanly
        let lineSource = "Rollback plan\nNext line"
        let tripleClickRange = NSRange(location: 0, length: 14)

        let boldEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .bold, in: lineSource, selection: tripleClickRange)
        )
        let boldedLine = boldEdit.applying(to: lineSource)
        XCTAssertEqual(boldEdit.replacementRange, NSRange(location: 0, length: 13))
        XCTAssertEqual(boldedLine, "**Rollback plan**\nNext line")
        XCTAssertEqual(boldEdit.resultingSelection, NSRange(location: 2, length: 13))

        let unwrapViaTripleClick = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .bold, in: boldedLine, selection: NSRange(location: 0, length: 18))
        )
        XCTAssertEqual(unwrapViaTripleClick.applying(to: boldedLine), lineSource)
        XCTAssertEqual(unwrapViaTripleClick.resultingSelection, NSRange(location: 0, length: 13))

        let italicEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .italic, in: lineSource, selection: tripleClickRange)
        )
        XCTAssertEqual(italicEdit.applying(to: lineSource), "*Rollback plan*\nNext line")
        XCTAssertEqual(italicEdit.resultingSelection, NSRange(location: 1, length: 13))

        let codeEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .inlineCode, in: lineSource, selection: tripleClickRange)
        )
        XCTAssertEqual(codeEdit.applying(to: lineSource), "`Rollback plan`\nNext line")
        XCTAssertEqual(codeEdit.resultingSelection, NSRange(location: 1, length: 13))

        // 5. Unicode (surrogate pair + combining mark) preserves UTF-16 offsets when trimming outer whitespace
        let paddedUnicodeSource = "  Hi 🚀 e\u{0301}  \nNext"
        let paddedUnicodeRange = NSRange(location: 0, length: 13)
        let unicodeBoldEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .bold, in: paddedUnicodeSource, selection: paddedUnicodeRange)
        )
        XCTAssertEqual(unicodeBoldEdit.replacementRange, NSRange(location: 2, length: 8))
        // Swift strings compare e\u{0301} and \u{00E9} as equal, so compare bytes.
        let unicodeBold = unicodeBoldEdit.applying(to: paddedUnicodeSource)
        XCTAssertEqual(Array(unicodeBold.utf8), Array("  **Hi 🚀 e\u{0301}**  \nNext".utf8))
        XCTAssertEqual(unicodeBoldEdit.resultingSelection, NSRange(location: 4, length: 8))
        XCTAssertEqual(
            Array((unicodeBold as NSString).substring(with: unicodeBoldEdit.resultingSelection).utf8),
            Array("Hi 🚀 e\u{0301}".utf8)
        )

        let unicodeLinkEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .link, in: paddedUnicodeSource, selection: paddedUnicodeRange)
        )
        XCTAssertEqual(unicodeLinkEdit.replacementRange, NSRange(location: 2, length: 8))
        let unicodeLink = unicodeLinkEdit.applying(to: paddedUnicodeSource)
        XCTAssertEqual(Array(unicodeLink.utf8), Array("  [Hi 🚀 e\u{0301}](url)  \nNext".utf8))
        XCTAssertEqual(unicodeLinkEdit.resultingSelection, NSRange(location: 13, length: 3))
        XCTAssertEqual((unicodeLink as NSString).substring(with: unicodeLinkEdit.resultingSelection), "url")

        // 6. Whitespace/newline-only selection never wraps newlines inside markers
        let blankLineSource = "Line 1\n   \nLine 3"
        let blankLineSelection = NSRange(location: 7, length: 4) // "   \n"
        let blankBoldEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .bold, in: blankLineSource, selection: blankLineSelection)
        )
        let boldedBlank = blankBoldEdit.applying(to: blankLineSource)
        XCTAssertEqual(blankBoldEdit.replacementRange, NSRange(location: 7, length: 0))
        XCTAssertEqual(boldedBlank, "Line 1\n****   \nLine 3")
        XCTAssertEqual(blankBoldEdit.resultingSelection, NSRange(location: 9, length: 0))

        let toggleBlankBoldOff = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .bold,
                in: boldedBlank,
                selection: blankBoldEdit.resultingSelection
            )
        )
        XCTAssertEqual(toggleBlankBoldOff.applying(to: boldedBlank), blankLineSource)
        XCTAssertEqual(toggleBlankBoldOff.resultingSelection, NSRange(location: 7, length: 0))

        let blankLinkEdit = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .link, in: blankLineSource, selection: blankLineSelection)
        )
        XCTAssertEqual(blankLinkEdit.replacementRange, NSRange(location: 7, length: 0))
        XCTAssertEqual(blankLinkEdit.applying(to: blankLineSource), "Line 1\n[](url)   \nLine 3")
        XCTAssertEqual(blankLinkEdit.resultingSelection, NSRange(location: 8, length: 0))

        // 7. Inline code already containing CommonMark interior spaces still unwraps cleanly
        let spacedCode = "` foo `"
        let unwrapSpacedCode = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(
                command: .inlineCode,
                in: spacedCode,
                selection: NSRange(location: 1, length: 5)
            )
        )
        XCTAssertEqual(unwrapSpacedCode.applying(to: spacedCode), " foo ")
        XCTAssertEqual(unwrapSpacedCode.resultingSelection, NSRange(location: 0, length: 5))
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

    func testHeadingFormatsEverySelectedLineExceptBlanks() throws {
        // The selection ends at the start of C, so C isn't part of it.
        let source = "A\n\nB\nC"
        let selection = NSRange(location: 0, length: 5)
        let add = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .heading(level: 2), in: source, selection: selection)
        )
        let headings = add.applying(to: source)
        XCTAssertEqual(headings, "## A\n\n## B\nC")
        // Like bold, the new marker stays outside the selection, which still starts at A and stops before C.
        XCTAssertEqual(add.resultingSelection, NSRange(location: 3, length: 8))
        XCTAssertEqual((headings as NSString).substring(with: add.resultingSelection), "A\n\n## B\n")

        let toggleOff = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .heading(level: 2), in: headings, selection: add.resultingSelection)
        )
        XCTAssertEqual(toggleOff.applying(to: headings), source)
        XCTAssertEqual(toggleOff.resultingSelection, selection)

        let mixed = "# A\n\n### B\nC"
        let clear = try XCTUnwrap(
            EditorMarkdownFormatter.makeEdit(command: .clearHeading, in: mixed, selection: NSRange(location: 0, length: 11))
        )
        XCTAssertEqual(clear.applying(to: mixed), source)
        XCTAssertEqual(clear.resultingSelection, selection)
    }

    // MARK: - Conflict Hunk Merging

    func testConflictMergerAppliesSingleDiskHunkPreservingOtherDraftEdits() throws {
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
        let secondHunk = try XCTUnwrap(diff.hunks.dropFirst().first)
        XCTAssertEqual(EditorConflictMerger.diskCopyText(for: secondHunk), "Disk rollback steps verified.")

        let snapshot = EditorConflictDiffSnapshot(
            inputPair: EditorConflictDiffPair(draftText: draft, diskText: disk),
            result: diff
        )
        let merged = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(secondHunk, from: snapshot, toDraft: draft, diskText: disk)
        )
        let expected = "# Migration Plan\n\nDraft intro stays untouched.\n\nAlpha\nBeta\nGamma\nDelta\nEpsilon\n\nDisk rollback steps verified."
        XCTAssertEqual(Data(merged.utf8), Data(expected.utf8), merged)
    }

    func testConflictMergerHandlesEmptyDraftInsertion() throws {
        let draft = ""
        let disk = "# Fresh Disk Content\nSecond line\n"
        let diff = DocumentDiffEngine.diff(prior: draft, current: disk, format: .markdown)
        let firstHunk = try XCTUnwrap(diff.hunks.first)
        let snapshot = EditorConflictDiffSnapshot(
            inputPair: EditorConflictDiffPair(draftText: draft, diskText: disk),
            result: diff
        )
        let merged = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(firstHunk, from: snapshot, toDraft: draft, diskText: disk)
        )
        XCTAssertEqual(merged, disk)
    }

    func testConflictStateAndDiffPairDistinguishCanonicallyEquivalentUnicodeBytes() {
        let nfd = "cafe\u{0301}\n"
        let nfc = "caf\u{00E9}\n"
        XCTAssertEqual(nfd, nfc)
        XCTAssertFalse(SourceTextCodec.utf8BytesEqual(nfd, nfc))

        let nfdConflict = EditorConflictState(diskText: nfd, diskRevisionLabel: "rev-1")
        let nfcConflict = EditorConflictState(diskText: nfc, diskRevisionLabel: "rev-1")
        XCTAssertNotEqual(nfdConflict, nfcConflict)
        XCTAssertEqual(nfdConflict, EditorConflictState(diskText: nfd, diskRevisionLabel: "rev-1"))

        let nfdPair = EditorConflictDiffPair(draftText: "draft\n", diskText: nfd)
        let nfcPair = EditorConflictDiffPair(draftText: "draft\n", diskText: nfc)
        XCTAssertNotEqual(nfdPair, nfcPair)
    }

    func testConflictMergerSnapshotAppliesValidHunkAndRejectsStaleDraftDoubleClickAndDiskChanges() throws {
        let draft = [
            "# Plan",
            "Intro draft",
            "Alpha",
            "Beta",
            "Gamma",
            "Draft rollback"
        ].joined(separator: "\n")

        let disk = [
            "# Plan",
            "Intro disk",
            "Alpha",
            "Beta",
            "Gamma",
            "Disk rollback cafe\u{0301}"
        ].joined(separator: "\n")

        let pair = EditorConflictDiffPair(draftText: draft, diskText: disk)
        let diff = DocumentDiffEngine.diff(
            prior: pair.draftText,
            current: pair.diskText,
            format: .markdown,
            limits: DocumentDiffLimits(contextLines: 1)
        )
        let snapshot = EditorConflictDiffSnapshot(inputPair: pair, result: diff)
        XCTAssertEqual(diff.hunks.count, 2)
        let rollbackHunk = try XCTUnwrap(diff.hunks.dropFirst().first)

        // Valid merge succeeds for the exact matching (draft, disk) snapshot.
        let merged = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(rollbackHunk, from: snapshot, toDraft: draft, diskText: disk)
        )
        // Compare bytes because String equality also accepts a precomposed é.
        let expected = "# Plan\nIntro draft\nAlpha\nBeta\nGamma\nDisk rollback cafe\u{0301}"
        XCTAssertEqual(Data(merged.utf8), Data(expected.utf8), merged)

        // Stale after inserting a line in the draft before recompute finishes.
        let editedDraft = "Added line\n" + draft
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(rollbackHunk, from: snapshot, toDraft: editedDraft, diskText: disk)
        )

        // Stale on double-click against the already-merged draft.
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(rollbackHunk, from: snapshot, toDraft: merged, diskText: disk)
        )

        // Stale after a third disk change, including a Unicode canonically equivalent disk revision.
        let thirdDisk = disk.replacingOccurrences(of: "cafe\u{0301}", with: "caf\u{00E9}")
        XCTAssertEqual(disk, thirdDisk)
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(rollbackHunk, from: snapshot, toDraft: draft, diskText: thirdDisk)
        )
    }

    func testConflictMergerRejectsTruncated6000LineDiffInsteadOfWipingDraft() throws {
        // 6,000-line draft (~45 KB) vs 6,000 different disk lines (~45 KB):
        // DocumentDiffEngine clips at maxDisplayedLines (6,000 deletes, 0 inserts).
        let draft = (1...6_000).map { "d-\($0)" }.joined(separator: "\n") + "\n"
        let disk = (1...6_000).map { "k-\($0)" }.joined(separator: "\n") + "\n"
        XCTAssertGreaterThan(draft.utf8.count, 30_000)
        XCTAssertLessThan(draft.utf8.count, DocumentDiffLimits.default.maxInputBytes)

        let pair = EditorConflictDiffPair(draftText: draft, diskText: disk)
        let diff = DocumentDiffEngine.diff(
            prior: pair.draftText,
            current: pair.diskText,
            format: .markdown,
            limits: .default
        )
        let clippedHunk = try XCTUnwrap(diff.hunks.first)
        XCTAssertTrue(diff.isTruncated)
        XCTAssertEqual(clippedHunk.removedCount, 6_000)
        XCTAssertEqual(clippedHunk.addedCount, 0)
        XCTAssertEqual(clippedHunk.currentLineCount, 0)

        let snapshot = EditorConflictDiffSnapshot(inputPair: pair, result: diff)
        XCTAssertTrue(snapshot.isIncompleteComparison)
        XCTAssertFalse(snapshot.canMergeHunks)

        let guidance = try XCTUnwrap(snapshot.incompleteComparisonGuidance)
        XCTAssertTrue(guidance.contains("side by side"))

        // Snapshot-backed hunk merge must fail closed rather than wiping the draft.
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(clippedHunk, from: snapshot, toDraft: draft, diskText: disk)
        )
    }

    func testConflictMergerRejectsOmittedHunksBoundedFallbackAndDisplayLineClipping() throws {
        // 1. Omitted hunks via maxHunks limit
        var draftLines: [String] = []
        var diskLines: [String] = []
        for section in 0..<6 {
            draftLines.append("## Section \(section)")
            diskLines.append("## Section \(section)")
            for row in 0..<6 {
                let line = "Row \(section)-\(row)"
                draftLines.append(row == 3 ? "\(line) draft" : line)
                diskLines.append(row == 3 ? "\(line) disk" : line)
            }
        }
        let omittedDraft = draftLines.joined(separator: "\n") + "\n"
        let omittedDisk = diskLines.joined(separator: "\n") + "\n"
        let omittedPair = EditorConflictDiffPair(draftText: omittedDraft, diskText: omittedDisk)
        let omittedDiff = DocumentDiffEngine.diff(
            prior: omittedPair.draftText,
            current: omittedPair.diskText,
            format: .markdown,
            limits: DocumentDiffLimits(maxHunks: 2, contextLines: 1)
        )
        XCTAssertGreaterThan(omittedDiff.summary.omittedHunks, 0)
        let omittedSnapshot = EditorConflictDiffSnapshot(inputPair: omittedPair, result: omittedDiff)
        XCTAssertTrue(omittedSnapshot.isIncompleteComparison)
        XCTAssertFalse(omittedSnapshot.canMergeHunks)
        let omittedHunk = try XCTUnwrap(omittedDiff.hunks.first)
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(omittedHunk, from: omittedSnapshot, toDraft: omittedDraft, diskText: omittedDisk)
        )

        // 2. Bounded fallback (> maxInputBytes) that still returns preview hunks
        let fallbackLimits = DocumentDiffLimits(maxInputBytes: 2_048, fallbackPreviewBytes: 1_024)
        let fallbackDraft = "Draft opening line.\n" + String(repeating: "Shared body line.\n", count: 200)
        let fallbackDisk = "Disk opening line.\n" + String(repeating: "Shared body line.\n", count: 200)
        let fallbackPair = EditorConflictDiffPair(draftText: fallbackDraft, diskText: fallbackDisk)
        let fallbackDiff = DocumentDiffEngine.diff(
            prior: fallbackPair.draftText,
            current: fallbackPair.diskText,
            format: .markdown,
            limits: fallbackLimits
        )
        XCTAssertTrue(fallbackDiff.isBoundedFallback)
        let fallbackHunk = try XCTUnwrap(fallbackDiff.hunks.first)
        let fallbackSnapshot = EditorConflictDiffSnapshot(inputPair: fallbackPair, result: fallbackDiff)
        XCTAssertTrue(fallbackSnapshot.isIncompleteComparison)
        XCTAssertFalse(fallbackSnapshot.canMergeHunks)
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(fallbackHunk, from: fallbackSnapshot, toDraft: fallbackDraft, diskText: fallbackDisk)
        )

        // 3. Display line clipping without hitting edit complexity budget
        let clipDraft = (1...25).map { "draft-line-\($0)" }.joined(separator: "\n") + "\n"
        let clipDisk = (1...25).map { "disk-line-\($0)" }.joined(separator: "\n") + "\n"
        let clipPair = EditorConflictDiffPair(draftText: clipDraft, diskText: clipDisk)
        let clipDiff = DocumentDiffEngine.diff(
            prior: clipPair.draftText,
            current: clipPair.diskText,
            format: .markdown,
            limits: DocumentDiffLimits(maxEditDistance: 200, maxDisplayedLines: 20)
        )
        XCTAssertTrue(clipDiff.isTruncated)
        let clipHunk = try XCTUnwrap(clipDiff.hunks.first)
        let clipSnapshot = EditorConflictDiffSnapshot(inputPair: clipPair, result: clipDiff)
        XCTAssertTrue(clipSnapshot.isIncompleteComparison)
        XCTAssertFalse(clipSnapshot.canMergeHunks)
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(clipHunk, from: clipSnapshot, toDraft: clipDraft, diskText: clipDisk)
        )
    }

    func testConflictMergerHandlesNormalInsertDeleteZeroContextLargeLineAndTrailingNewlines() throws {
        // 1. Ordinary safe merge: pure middle insertion + pure middle deletion with default context
        let baseLines = ["L1", "L2", "L3", "L4", "L5", "L6"]
        let insertedDisk = ["L1", "L2", "L3", "NEW1", "NEW2", "L4", "L5", "L6"].joined(separator: "\n") + "\n"
        let baseDraft = baseLines.joined(separator: "\n") + "\n"
        let insertPair = EditorConflictDiffPair(draftText: baseDraft, diskText: insertedDisk)
        let insertDiff = DocumentDiffEngine.diff(prior: insertPair.draftText, current: insertPair.diskText, format: .markdown)
        let insertSnapshot = EditorConflictDiffSnapshot(inputPair: insertPair, result: insertDiff)
        XCTAssertTrue(insertSnapshot.canMergeHunks)
        let insertHunk = try XCTUnwrap(insertDiff.hunks.first)
        let mergedInsert = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(insertHunk, from: insertSnapshot, toDraft: baseDraft, diskText: insertedDisk)
        )
        XCTAssertEqual(mergedInsert, insertedDisk)

        let deletedDraft = insertedDisk
        let deletedDisk = baseDraft
        let deletePair = EditorConflictDiffPair(draftText: deletedDraft, diskText: deletedDisk)
        let deleteDiff = DocumentDiffEngine.diff(prior: deletePair.draftText, current: deletePair.diskText, format: .markdown)
        let deleteSnapshot = EditorConflictDiffSnapshot(inputPair: deletePair, result: deleteDiff)
        XCTAssertTrue(deleteSnapshot.canMergeHunks)
        let deleteHunk = try XCTUnwrap(deleteDiff.hunks.first)
        let mergedDelete = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(deleteHunk, from: deleteSnapshot, toDraft: deletedDraft, diskText: deletedDisk)
        )
        XCTAssertEqual(mergedDelete, deletedDisk)

        // 2. Legitimate full deletion when disk is actually empty succeeds
        let nonEmptyDraft = "Only draft line 1\nOnly draft line 2\n"
        let emptyDiskPair = EditorConflictDiffPair(draftText: nonEmptyDraft, diskText: "")
        let emptyDiskDiff = DocumentDiffEngine.diff(prior: emptyDiskPair.draftText, current: "", format: .markdown)
        let emptyDiskSnapshot = EditorConflictDiffSnapshot(inputPair: emptyDiskPair, result: emptyDiskDiff)
        XCTAssertTrue(emptyDiskSnapshot.canMergeHunks)
        let emptyDiskHunk = try XCTUnwrap(emptyDiskDiff.hunks.first)
        XCTAssertEqual(
            EditorConflictMerger.applyDiskHunk(emptyDiskHunk, from: emptyDiskSnapshot, toDraft: nonEmptyDraft, diskText: ""),
            ""
        )

        // 3. Zero-context pure insertion after an earlier shifted hunk anchors accurately via snapshot,
        //    and fails closed without snapshot instead of inserting at a shifted offset.
        let zcDraft = "A\nB\nC\nD\nE\n"
        let zcDisk = "X1\nX2\nA\nB\nC\nY1\nD\nE\n"
        let zcPair = EditorConflictDiffPair(draftText: zcDraft, diskText: zcDisk)
        let zcDiff = DocumentDiffEngine.diff(
            prior: zcPair.draftText,
            current: zcPair.diskText,
            format: .markdown,
            limits: DocumentDiffLimits(contextLines: 0)
        )
        XCTAssertEqual(zcDiff.hunks.count, 2)
        let zcSnapshot = EditorConflictDiffSnapshot(inputPair: zcPair, result: zcDiff)
        XCTAssertTrue(zcSnapshot.canMergeHunks)
        let secondInsertHunk = try XCTUnwrap(zcDiff.hunks.dropFirst().first)
        XCTAssertEqual(
            EditorConflictMerger.applyDiskHunk(secondInsertHunk, from: zcSnapshot, toDraft: zcDraft, diskText: zcDisk),
            "A\nB\nC\nY1\nD\nE\n"
        )

        // 4. Long single line (> maxLineDisplayLength) merges full unclipped bytes without using displayText
        let longPrefix = String(repeating: "a", count: 4_500)
        let longDraft = "Header\n\(longPrefix)DRAFT_TAIL\nFooter\n"
        let longDisk = "Header\n\(longPrefix)DISK_TAIL\nFooter\n"
        let longPair = EditorConflictDiffPair(draftText: longDraft, diskText: longDisk)
        let longDiff = DocumentDiffEngine.diff(prior: longPair.draftText, current: longPair.diskText, format: .markdown)
        let longHunk = try XCTUnwrap(longDiff.hunks.first)
        XCTAssertTrue(longHunk.lines.contains(where: \.isClipped))
        let longSnapshot = EditorConflictDiffSnapshot(inputPair: longPair, result: longDiff)
        XCTAssertTrue(longSnapshot.canMergeHunks)
        XCTAssertTrue(try XCTUnwrap(EditorConflictView.clippingGuidance(for: longHunk)).contains("Edit Text"))
        XCTAssertNil(EditorConflictView.clippingGuidance(for: secondInsertHunk))
        XCTAssertEqual(EditorConflictMerger.diskCopyText(for: longHunk), "\(longPrefix)DISK_TAIL")
        XCTAssertEqual(
            EditorConflictMerger.applyDiskHunk(longHunk, from: longSnapshot, toDraft: longDraft, diskText: longDisk),
            longDisk
        )

        // 5. Trailing newline handling: non-EOF hunk preserves draft's lack of trailing newline;
        //    empty draft adopts disk's trailing newline state.
        let noTrailingDraft = "Top draft\nM1\nM2\nM3\nM4\nBottom"
        let trailingDisk = "Top disk\nM1\nM2\nM3\nM4\nBottom\n"
        let nlPair = EditorConflictDiffPair(draftText: noTrailingDraft, diskText: trailingDisk)
        let nlDiff = DocumentDiffEngine.diff(
            prior: nlPair.draftText,
            current: nlPair.diskText,
            format: .markdown,
            limits: DocumentDiffLimits(contextLines: 1)
        )
        let nlSnapshot = EditorConflictDiffSnapshot(inputPair: nlPair, result: nlDiff)
        let topHunk = try XCTUnwrap(nlDiff.hunks.first)
        XCTAssertEqual(
            EditorConflictMerger.applyDiskHunk(topHunk, from: nlSnapshot, toDraft: noTrailingDraft, diskText: trailingDisk),
            "Top disk\nM1\nM2\nM3\nM4\nBottom"
        )

        let noNewlineDisk = "Fresh single line"
        let emptyPair = EditorConflictDiffPair(draftText: "", diskText: noNewlineDisk)
        let emptyDiff = DocumentDiffEngine.diff(prior: "", current: noNewlineDisk, format: .markdown)
        let emptySnapshot = EditorConflictDiffSnapshot(inputPair: emptyPair, result: emptyDiff)
        let emptyHunk = try XCTUnwrap(emptyDiff.hunks.first)
        XCTAssertEqual(
            EditorConflictMerger.applyDiskHunk(emptyHunk, from: emptySnapshot, toDraft: "", diskText: noNewlineDisk),
            noNewlineDisk
        )
    }

    func testDiskCopyTextReturnsEmptyForRemovalOnlyHunksAndCopiesAddedLinesOnly() throws {
        // 1. Removal-only hunk WITH surrounding context lines must not copy unchanged context lines.
        let draftWithExtra = ["L1", "L2", "Removed A", "Removed B", "L3", "L4"].joined(separator: "\n") + "\n"
        let diskRemoved = ["L1", "L2", "L3", "L4"].joined(separator: "\n") + "\n"
        let removalDiff = DocumentDiffEngine.diff(
            prior: draftWithExtra,
            current: diskRemoved,
            format: .markdown,
            limits: DocumentDiffLimits(contextLines: 2)
        )
        let removalHunk = try XCTUnwrap(removalDiff.hunks.first)
        XCTAssertTrue(removalHunk.lines.contains(where: { $0.kind == .context }))
        XCTAssertTrue(removalHunk.lines.contains(where: { $0.kind == .removed }))
        XCTAssertFalse(removalHunk.lines.contains(where: { $0.kind == .added }))
        XCTAssertEqual(EditorConflictMerger.diskCopyText(for: removalHunk), "")

        // 2. Removal-only hunk WITHOUT context lines (e.g. disk empty) also returns "".
        let fullDeleteDiff = DocumentDiffEngine.diff(prior: "Only line\n", current: "", format: .markdown)
        let fullDeleteHunk = try XCTUnwrap(fullDeleteDiff.hunks.first)
        XCTAssertEqual(EditorConflictMerger.diskCopyText(for: fullDeleteHunk), "")

        // 3. Pure insertion hunk copies only the added disk lines (excluding context).
        let insertDiff = DocumentDiffEngine.diff(
            prior: diskRemoved,
            current: draftWithExtra,
            format: .markdown,
            limits: DocumentDiffLimits(contextLines: 2)
        )
        let insertHunk = try XCTUnwrap(insertDiff.hunks.first)
        XCTAssertEqual(EditorConflictMerger.diskCopyText(for: insertHunk), "Removed A\nRemoved B")

        // 4. Replacement hunk copies only the added disk lines (excluding context and removed lines).
        let replacedDisk = ["L1", "L2", "Disk Replacement 1", "Disk Replacement 2", "L3", "L4"].joined(separator: "\n") + "\n"
        let replaceDiff = DocumentDiffEngine.diff(
            prior: draftWithExtra,
            current: replacedDisk,
            format: .markdown,
            limits: DocumentDiffLimits(contextLines: 2)
        )
        let replaceHunk = try XCTUnwrap(replaceDiff.hunks.first)
        XCTAssertEqual(EditorConflictMerger.diskCopyText(for: replaceHunk), "Disk Replacement 1\nDisk Replacement 2")
    }

    // MARK: - Line & Cursor Metrics

    func testIncrementalLineOffsetsMatchFullRebuildAcrossUnicodeAndNewlines() {
        let text = "🚀\nA\n\ne\u{0301}Z\n"
        let original = EditorLineIndex(text: text)
        let positions = text.indices.map { $0.utf16Offset(in: text) } + [text.utf16.count]
        for start in positions {
            for end in positions where end >= start {
                let range = NSRange(location: start, length: end - start)
                for replacement in ["", "\n", "\n\n", "café", "🌙\n\n航海\n"] {
                    let updated = (text as NSString).replacingCharacters(in: range, with: replacement)
                    let incremental = EditorLineIndex(updating: original, range: range, replacement: replacement)
                    XCTAssertEqual(incremental, EditorLineIndex(text: updated))
                }
            }
        }
    }

    func testLineIndexComputesLineColumnAndEmojiSelection() {
        let text = "Line 1\nHi 🚀 there\nLine 3"
        let index = EditorLineIndex(text: text)
        // Caret after "Hi 🚀 " -> UTF-16 offset: "Line 1\n"(7) + "Hi "(3) + "🚀"(2) + " "(1) = 13
        let metrics = index.cursorMetrics(
            in: text,
            selection: EditorSelection(location: 13, length: 5) // "there"
        )
        XCTAssertEqual(metrics.line, 2)
        XCTAssertEqual(metrics.column, 6) // H(1) i(2) ' '(3) 🚀(4) ' '(5) -> col 6
        XCTAssertEqual(index.lineCount, 3)
        XCTAssertEqual(metrics.selectedCharacterCount, 5)
    }

    func testLineIndexCacheReusesIndexAndSelectionMetricsAcrossRepeatedEvaluations() {
        let prefixLines = (1...2000).map { "Line \($0): plain markdown content." }
        let unicodeLine = "Hi e\u{0301} 👨‍👩‍👧‍👦 🇺🇸 end"
        let prefixText = prefixLines.joined(separator: "\n") + "\n"
        let text = prefixText + unicodeLine + "\nFinal line"
        let unicodeLineStart = (prefixText as NSString).length
        let finalLineStart = unicodeLineStart + (unicodeLine as NSString).length + 1
        let fullSelection = EditorSelection(location: 0, length: (text as NSString).length)

        #if DEBUG
            var indexRebuildCount = 0
            var metricsComputeCount = 0
            let cache = EditorLineIndexCache(
                indexBuilder: { source in
                    indexRebuildCount += 1
                    return EditorLineIndex(text: source)
                },
                metricsBuilder: { index, source, selection in
                    metricsComputeCount += 1
                    return index.cursorMetrics(in: source, selection: selection)
                }
            )
        #else
            let cache = EditorLineIndexCache()
        #endif

        let atStart = cache.cursorMetrics(for: text, selection: EditorSelection(location: 0, length: 0))
        XCTAssertEqual(atStart, EditorCursorMetrics(line: 1, column: 1, selectedCharacterCount: 0))

        // Collapsed caret inside ZWJ family emoji snaps cleanly to grapheme start without selection.
        let midZWJ = cache.cursorMetrics(
            for: text,
            selection: EditorSelection(location: unicodeLineStart + 10, length: 0)
        )
        XCTAssertEqual(midZWJ, EditorCursorMetrics(line: 2001, column: 6, selectedCharacterCount: 0))

        // Non-empty selection starting inside combining accent and ending inside flag expands to 5 graphemes.
        let unicodeSelection = cache.cursorMetrics(
            for: text,
            selection: EditorSelection(location: unicodeLineStart + 4, length: 16)
        )
        XCTAssertEqual(unicodeSelection, EditorCursorMetrics(line: 2001, column: 4, selectedCharacterCount: 5))

        // Selection at "end" after multi-unit graphemes matches uncached EditorLineIndex directly.
        let endWordSelection = EditorSelection(location: unicodeLineStart + 23, length: 3)
        let endWord = cache.cursorMetrics(for: text, selection: endWordSelection)
        let uncachedEndWord = EditorLineIndex(text: text).cursorMetrics(in: text, selection: endWordSelection)
        XCTAssertEqual(endWord, EditorCursorMetrics(line: 2001, column: 10, selectedCharacterCount: 3))
        XCTAssertEqual(endWord, uncachedEndWord)

        // Final line caret.
        let atFinalLine = cache.cursorMetrics(
            for: text,
            selection: EditorSelection(location: finalLineStart, length: 0)
        )
        XCTAssertEqual(atFinalLine, EditorCursorMetrics(line: 2002, column: 1, selectedCharacterCount: 0))

        // Cmd+A full-document selection computes once, then repeated status-bar evaluations hit the cache.
        let selectAllFirst = cache.cursorMetrics(for: text, selection: fullSelection)
        let selectAllSecond = cache.cursorMetrics(for: text, selection: fullSelection)
        let selectAllThird = cache.cursorMetrics(for: text, selection: fullSelection)
        XCTAssertEqual(selectAllFirst, EditorCursorMetrics(line: 1, column: 1, selectedCharacterCount: text.count))
        XCTAssertEqual(selectAllSecond, selectAllFirst)
        XCTAssertEqual(selectAllThird, selectAllFirst)

        // Distinct buffer with identical UTF-8 bytes also reuses both cached index and cached metrics.
        let copiedText = String(decoding: Array(text.utf8), as: UTF8.self)
        let selectAllCopied = cache.cursorMetrics(for: copiedText, selection: fullSelection)
        XCTAssertEqual(selectAllCopied, selectAllFirst)

        #if DEBUG
            XCTAssertEqual(indexRebuildCount, 1)
            XCTAssertEqual(metricsComputeCount, 6)
        #endif

        // Replacing NFD with canonically equivalent NFC invalidates both line index and cached selection metrics,
        // even when queried with the exact same EditorSelection value.
        let nfcText = prefixText + "Hi \u{00E9} 👨‍👩‍👧‍👦 🇺🇸 end\nFinal line"
        let nfcSameSelection = cache.cursorMetrics(for: nfcText, selection: fullSelection)
        XCTAssertEqual(nfcSameSelection, EditorCursorMetrics(line: 1, column: 1, selectedCharacterCount: nfcText.count))

        let nfcEndWord = cache.cursorMetrics(
            for: nfcText,
            selection: EditorSelection(location: unicodeLineStart + 22, length: 3)
        )
        XCTAssertEqual(nfcEndWord, EditorCursorMetrics(line: 2001, column: 10, selectedCharacterCount: 3))

        // Direct lineIndex(for:) update with new text invalidates previously cached cursor metrics
        // even when queried with the exact same selection.
        let sharedSelection = EditorSelection(location: 2, length: 2)
        let firstShortText = "Alpha\nBeta"
        let firstShortMetrics = cache.cursorMetrics(for: firstShortText, selection: sharedSelection)
        XCTAssertEqual(firstShortMetrics, EditorCursorMetrics(line: 1, column: 3, selectedCharacterCount: 2))

        let secondShortText = "A\nBeta"
        let secondShortIndex = cache.lineIndex(for: secondShortText)
        XCTAssertEqual(secondShortIndex.lineCount, 2)
        let secondShortMetrics = cache.cursorMetrics(for: secondShortText, selection: sharedSelection)
        XCTAssertEqual(secondShortMetrics, EditorCursorMetrics(line: 2, column: 1, selectedCharacterCount: 2))
        let secondShortMetricsRepeated = cache.cursorMetrics(for: secondShortText, selection: sharedSelection)
        XCTAssertEqual(secondShortMetricsRepeated, secondShortMetrics)

        #if DEBUG
            XCTAssertEqual(indexRebuildCount, 4)
            XCTAssertEqual(metricsComputeCount, 10)
        #endif
    }
}
