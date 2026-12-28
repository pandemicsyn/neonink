import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import SwiftUI
import XCTest

@MainActor
final class LiveFoldingInteractionTests: XCTestCase {
    private let source = "# A\nsecret\n# B\nvisible\n# C\nmore"
    private let id = DocumentID(libraryID: UUID(), relativePath: "Note.md")
    private var notices: [String] = []

    private func editor(_ text: String, saved: Bool = false, dialect: MarkdownDialect = .init()) async throws -> MarkdownSourceTextView {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 500)
        view.fallbackUndoManager = UndoManager()
        view.replaceDocumentTextWithoutUndo(text, selection: .init(), clearUndoStack: true)
        let root = FileManager.default.temporaryDirectory
        view.setPresentation(.init(fileURL: root.appendingPathComponent("Note.md"), libraryRoot: root),
                             theme: AppearancePreferences.default.snapshot(for: .light))
        let state = MarkdownFoldState()
        state.update(id, source: text, dialect: dialect, editing: true)
        await state.pending?.value
        if saved { state.foldAll() }
        let folding = LiveFolding(view: view, state: state, documentID: id) { [weak self] in self?.notices.append($0) }
        view.folding = folding
        folding.sync()
        let layout = try XCTUnwrap(view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        folding.updateButtons()
        return view
    }

    func testSharedFoldLabelUsesClosedButtonOwnerAndSurvivesReparse() async throws {
        let text = "- # First\n  - nested\n  # Second\n  body\n- sibling"
        let view = try await editor(text)
        let folding = try XCTUnwrap(view.folding)
        let shared = try XCTUnwrap(folding.state.model?.regions).filter { $0.label.utf16.lowerBound == 0 }
        XCTAssertEqual(shared.count, 2)
        let outer = try XCTUnwrap(shared.max { $0.body.utf16.count < $1.body.utf16.count })
        folding.performFold(.all)
        folding.updateButtons()
        XCTAssertNotNil(folding.buttons[outer.id])
        XCTAssertFalse(view.accessibilityValue()?.contains("Second") == true)
        folding.performFold(.current)
        XCTAssertTrue(view.accessibilityValue()?.contains("Second") == true)
        XCTAssertFalse(folding.state.closed.contains(outer.id))

        folding.performFold(.none)
        folding.toggle(outer.id)
        view.insertText("!", replacementRange: NSRange(location: text.utf16.count, length: 0))
        folding.state.update(id, source: view.string, dialect: .init(), editing: true)
        await folding.state.pending?.value
        folding.sync()
        XCTAssertEqual(view.foldFilter?.hidden, [outer.body.utf16])
    }

    func testSelectingVisibleHeadingThroughAccessibilityKeepsBodyClosed() async throws {
        let view = try await editor("# A\nbody\n# B\nend")
        view.folding?.performFold(.current)
        let heading = view.accessibilityRange(forLine: 0)
        XCTAssertEqual(heading, NSRange(location: 0, length: 4))
        view.setAccessibilitySelectedTextRange(heading)
        XCTAssertEqual(view.selectedRange(), heading)
        XCTAssertEqual(view.foldFilter?.hidden, [4..<9])
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.setAccessibilitySelectedTextRanges([NSValue(range: heading)])
        XCTAssertEqual(view.selectedRange(), heading)
        XCTAssertEqual(view.foldFilter?.hidden, [4..<9])
        view.setSelectedRange(NSRange(location: 0, length: 5))
        XCTAssertTrue(view.foldFilter?.hidden.isEmpty ?? true)
    }

    func testRawBreakAndCommentHeadingRemainInTheCorrectBody() async throws {
        let text = "<br>\n# First\n\nbody\n# %%hidden%%\nmore\n<br>\n# Last\nend"
        let view = try await editor(text, dialect: .init(hidesComments: true))
        let folding = try XCTUnwrap(view.folding)
        XCTAssertEqual(folding.state.model?.regions.count, 2)
        let first = try XCTUnwrap(folding.state.model?.regions.first)
        XCTAssertEqual(NSRange(first.body.utf16), (text as NSString).range(of: "\nbody\n# %%hidden%%\nmore\n<br>\n"))
        folding.toggle(first.id)
        XCTAssertEqual(view.accessibilityValue(), "<br>\n# First\n# Last\nend")
        view.scrollRangeToVisible((text as NSString).range(of: "more"))
        folding.toggle(first.id)
        await Task.yield()
        XCTAssertEqual(folding.state.closed, [first.id])
        XCTAssertEqual(view.foldFilter?.hidden, [first.body.utf16])
    }

    func testRevealUsesHalfOpenBodiesExceptWhenTypingAtTheEnd() async throws {
        let text = "# A\nalpha\n## B\nsecret\n# C\nend"
        let view = try await editor(text)
        let folding = try XCTUnwrap(view.folding)
        let regions = try XCTUnwrap(folding.state.model?.regions)
        XCTAssertEqual(regions.count, 3)
        guard regions.count == 3 else { return }
        folding.performFold(.all)
        let filter = try XCTUnwrap(view.foldFilter)
        XCTAssertEqual(filter.hidden, [regions[0].body.utf16, regions[2].body.utf16])
        let next = regions[0].body.utf16.upperBound
        XCTAssertFalse(filter.reveal(NSRange(location: next, length: 0)), "The end belongs to the next heading.")
        XCTAssertFalse(filter.reveal(NSRange(location: next, length: 2)))
        XCTAssertTrue(filter.reveal((text as NSString).range(of: "secret")))
        XCTAssertEqual(filter.hidden, [regions[2].body.utf16])
        await mainQueueTurn()
        XCTAssertEqual(folding.state.closed, [regions[2].id])

        folding.performFold(.all)
        let end = NSRange(location: text.utf16.count, length: 0)
        let last = try XCTUnwrap(view.foldFilter)
        XCTAssertFalse(last.reveal(end))
        XCTAssertTrue(last.reveal(end, editing: true), "Typing after a hidden last line must show it.")
        XCTAssertEqual(last.hidden, [regions[0].body.utf16])
        await mainQueueTurn()
        XCTAssertEqual(folding.state.closed, [regions[0].id, regions[1].id])
    }

    func testRightToLeftButtonClearsTheLine() async throws {
        let view = try await editor("# שלום\nbody")
        let button = try XCTUnwrap(view.folding?.buttons.values.first)
        let layout = try XCTUnwrap(view.textLayoutManager)
        let fragment = try XCTUnwrap(layout.textLayoutFragment(for: layout.documentRange.location))
        let line = try XCTUnwrap(fragment.textLineFragments.first)
        XCTAssertGreaterThanOrEqual(button.frame.minX, view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX + line.typographicBounds.maxX)
        XCTAssertLessThanOrEqual(button.frame.maxX, view.bounds.maxX)
    }

    func testPluralEditChecksAllRangesBeforeReplaceAllDragOrCorrection() async throws {
        let view = try await editor(source)
        let folding = try XCTUnwrap(view.folding)
        let regions = try XCTUnwrap(folding.state.model?.regions)
        let all = (source as NSString)
        for (ranges, strings) in [
            ([all.range(of: "secret"), all.range(of: "visible")], ["new", "new"]),
            ([NSRange(location: 0, length: 0), all.range(of: "secret")], ["secret", ""]),
            ([all.range(of: "secret")], ["corrected"])
        ] {
            folding.performFold(.all)
            XCTAssertFalse(view.shouldChangeText(inRanges: ranges.map(NSValue.init(range:)), replacementStrings: strings))
            XCTAssertEqual(view.foldFilter?.hidden, regions.dropFirst(ranges.count == 2 && ranges[0].length > 0 ? 2 : 1).map(\.body.utf16))
            XCTAssertEqual(view.string, source)
            XCTAssertFalse(view.undoManager!.canUndo)
        }
    }

    func testExternalReplacementAppliesAcrossFoldAndPreservesOtherSections() async throws {
        let view = try await editor(source)
        view.folding?.performFold(.all)
        let revised = source.replacingOccurrences(of: "secret", with: "revised")
        XCTAssertTrue(view.applyExternalTextChangeUndoably(to: revised, selection: .init()))
        XCTAssertEqual(view.string, revised)
        XCTAssertEqual(view.foldFilter?.hidden, [16..<24, 28..<32])
        XCTAssertEqual(view.accessibilityValue(), "# A\nrevised\n# B\n# C\n")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, source)
        XCTAssertEqual(view.foldFilter?.hidden, [15..<23, 27..<31])
        view.undoManager?.redo()
        XCTAssertEqual(view.string, revised)
        XCTAssertEqual(view.foldFilter?.hidden, [16..<24, 28..<32])
    }

    func testMultipleSelectionsCopyAndBlockDestructiveCommands() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let text = source as NSString
        for action in 0..<7 {
            let view = try await editor(source)
            view.folding?.performFold(.current)
            view.selectedRanges = [NSValue(range: NSRange(location: 0, length: 1)), NSValue(range: NSRange(location: 2, length: 10))]
            XCTAssertEqual(view.selectedRanges.count, 2)
            board.clearContents()
            XCTAssertTrue(view.writeSelection(to: board, types: [.string]))
            XCTAssertEqual(board.string(forType: .string), "#\nA\nsecret\n#")
            switch action {
            case 0: view.deleteForward(nil)
            case 1: view.deleteWordBackward(nil)
            case 2: view.deleteToEndOfParagraph(nil)
            case 3: view.paste(from: board)
            case 4: view.deleteToBeginningOfLine(nil)
            case 5: view.cut(nil)
            default: _ = view.readSelection(from: board, type: .string)
            }
            XCTAssertEqual(view.string, text as String)
            XCTAssertTrue(view.foldFilter?.hidden.isEmpty != false)
        }
    }

    func testVisibleLineQueriesAgreeAcrossUnicodeSeparators() async throws {
        let view = try await editor("# A\nbody\n# B\na\u{2028}b\u{2029}c\n")
        view.folding?.performFold(.current)
        XCTAssertEqual(view.foldFilter?.hidden, [4..<9])
        XCTAssertEqual(view.accessibilityValue(), "# A\n# B\na\u{2028}b\u{2029}c\n")
        let visible = try XCTUnwrap(view.accessibilityValue()) as NSString
        for i in 0...visible.length {
            let line = view.accessibilityLine(for: i)
            XCTAssertEqual(view.accessibilityRange(forLine: line), visible.lineRange(for: NSRange(location: i, length: 0)))
        }
    }

    func testEndInsertionAndAccessibleEndStayVisible() async throws {
        for action in 0..<4 {
            let view = try await editor(source)
            let last = try XCTUnwrap(view.folding?.state.model?.regions.last)
            view.folding?.toggle(last.id)
            let end = NSRange(location: source.utf16.count, length: 0)
            switch action {
            case 0:
                view.insertText("!", replacementRange: end)
            case 1:
                XCTAssertTrue(view.applyUndoableEdit(EditorTextEdit(replacementRange: end, replacementText: "!", resultingSelection: NSRange(location: end.location + 1, length: 0), actionName: "Add Attachments")))
            case 2:
                view.setSelectedRange(end)
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                board.setString("!", forType: .string)
                view.paste(from: board)
            default:
                view.setAccessibilitySelectedTextRange(NSRange(location: view.accessibilityNumberOfCharacters(), length: 0))
                XCTAssertEqual(view.selectedRange().location, last.body.utf16.lowerBound - 1)
                XCTAssertEqual(view.foldFilter?.hidden, [last.body.utf16])
                continue
            }
            XCTAssertEqual(view.accessibilityValue(), source + "!")
            XCTAssertTrue(view.foldFilter?.hidden.isEmpty != false)
        }
    }

    func testUndoReopensEveryParagraphInTheBody() async throws {
        let text = "# A\nfirst\nmiddle\nlast\n# B\nend"
        let view = try await editor(text)
        let layout = try XCTUnwrap(view.textLayoutManager)
        let content = try XCTUnwrap(view.textContentStorage)
        func offsets() -> [Int] {
            layout.ensureLayout(for: layout.documentRange)
            var result = [Int]()
            layout.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout]) {
                result.append(content.offset(from: content.documentRange.location, to: $0.rangeInElement.location))
                return true
            }
            return result
        }
        let initial = offsets()
        let height = layout.usageBoundsForTextContainer.height
        view.insertText("MIDDLE", replacementRange: (text as NSString).range(of: "middle"))
        view.breakUndoCoalescing()
        for redo in [false, true] {
            view.setSelectedRange(NSRange(location: 0, length: 0))
            view.folding?.performFold(.current)
            XCTAssertEqual(offsets().count, 3)
            if redo { view.undoManager?.redo() } else { view.undoManager?.undo() }
            XCTAssertEqual(offsets(), initial)
            // The line below gives up the fold’s spacing after the edit finishes.
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
            XCTAssertEqual(offsets(), initial)
            XCTAssertEqual(layout.usageBoundsForTextContainer.height, height, accuracy: 1)
        }
    }

    func testExpandedButtonsShiftUntilParsingAndDoNotCollapseAfterTyping() async throws {
        let view = try await editor(source)
        let folding = try XCTUnwrap(view.folding)
        let last = try XCTUnwrap(folding.state.model?.regions.last)
        view.insertText("!", replacementRange: NSRange(location: 2, length: 0))
        folding.state.update(id, source: view.string, dialect: .init(), editing: true)
        folding.sync()
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        folding.updateButtons()
        XCTAssertEqual(folding.buttons.count, 2)
        XCTAssertEqual(folding.buttons[last.id]?.toolTip, "Fold C")
        await folding.state.pending?.value
        folding.sync()
        folding.updateButtons()
        XCTAssertEqual(folding.buttons.count, 3)

        folding.state.foldAll()
        let replacement = LiveFolding(view: view, state: folding.state, documentID: id) { _ in }
        view.folding = replacement
        view.insertText("!", replacementRange: NSRange(location: 1, length: 0))
        folding.state.update(id, source: view.string, dialect: .init(), editing: true)
        await folding.state.pending?.value
        replacement.sync()
        XCTAssertNil(view.foldFilter)
    }

    func testFoldingWaitsForRangesAfterReparse() async throws {
        let view = try await editor(source)
        let folding = try XCTUnwrap(view.folding)
        let state = folding.state
        let old = try XCTUnwrap(state.model?.regions)
        folding.toggle(old[2].id)
        view.insertText("New line\n\n", replacementRange: NSRange(location: 0, length: 0))
        let edited = view.string
        state.update(id, source: edited, dialect: .init(), editing: true)
        await state.pending?.value
        let regions = try XCTUnwrap(state.model?.regions)
        XCTAssertEqual(regions.map(\.id), old.map(\.id))
        XCTAssertNotEqual(regions[1].body.utf16, old[1].body.utf16)

        // The parse is ready, but Live has not rebuilt its ranges. Opening is
        // safe, but it must not make the old ranges look current.
        folding.performFold(.none)
        XCTAssertNil(state.liveCount)
        folding.toggle(regions[1].id)
        folding.performFold(.all)
        folding.performFold(.current)
        XCTAssertNil(view.foldFilter)
        XCTAssertTrue(state.closed.isEmpty)

        folding.sync()
        XCTAssertEqual(state.liveCount, 0)
        folding.toggle(regions[1].id)
        XCTAssertEqual(view.foldFilter?.hidden, [regions[1].body.utf16])
        XCTAssertEqual(view.string, edited)
    }

    func testControlLabelsAndCoveredReveals() async throws {
        let text = "## [Chapter](url)\n- [ ] Task\n  - child\n##\nend"
        let view = try await editor(text)
        let folding = try XCTUnwrap(view.folding)
        let titles = Set(folding.buttons.values.compactMap(\.toolTip))
        XCTAssertEqual(titles, ["Fold Chapter", "Fold Task", "Fold section"])
        folding.performFold(.all)
        view.researchCovered = true
        view.scrollRangeToVisible((text as NSString).range(of: "child"))
        await Task.yield()
        view.researchCovered = false
        await Task.yield()
        XCTAssertEqual(folding.state.closed.count, 1)
    }

    func testDigitLeadingRTLHeadingAndNestedList() async throws {
        let view = try await editor("# 2026 مرحبا\n- 2026 مرحبا\n  - child")
        let layout = try XCTUnwrap(view.textLayoutManager)
        let content = try XCTUnwrap(view.textContentStorage)
        let folding = try XCTUnwrap(view.folding)
        let regions = try XCTUnwrap(folding.state.model?.regions)
        XCTAssertEqual(regions.count, 2)
        for region in regions {
            let button = try XCTUnwrap(folding.buttons[region.id])
            let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: region.label.utf16.lowerBound))
            let fragment = try XCTUnwrap(layout.textLayoutFragment(for: location))
            let line = try XCTUnwrap(fragment.textLineFragments.first)
            XCTAssertGreaterThanOrEqual(button.frame.minX, view.textContainerOrigin.x + fragment.layoutFragmentFrame.minX + line.typographicBounds.maxX)
            XCTAssertLessThanOrEqual(button.frame.maxX, view.bounds.maxX)
        }
    }

    func testMovementAndMarkedTextBesideCollapsedRichBlocks() async throws {
        let text = "# Intro\n| a | b |\n| - | - |\n| c | d |\n\n![x](missing.png)\n\n" + String(repeating: "    code\n", count: 20) + "# Later\nend"
        let view = try await editor(text)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 110))
        scroll.documentView = view
        let window = NSWindow(contentRect: scroll.bounds, styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = scroll
        defer { window.contentView = nil }
        let regions = try XCTUnwrap(view.folding?.state.model?.regions)
        view.folding?.performFold(.all)
        let target = (text as NSString).range(of: "Later").location
        view.setSelectedRange(NSRange(location: target, length: 0))
        view.moveUp(nil)
        XCTAssertLessThan(view.selectedRange().location, regions[0].body.utf16.lowerBound)
        view.moveDown(nil)
        XCTAssertGreaterThanOrEqual(view.selectedRange().location, regions[0].body.utf16.upperBound)
        view.pageUp(nil)
        view.pageDown(nil)
        XCTAssertFalse(regions.contains { $0.body.utf16.contains(view.selectedRange().location) })
        XCTAssertEqual(view.foldFilter?.hidden.count, 2)
        let insertion = NSRange(location: target, length: 0)
        view.setSelectedRange(insertion)
        view.scrollRangeToVisible(insertion)
        let before = view.firstRect(forCharacterRange: insertion, actualRange: nil)
        XCTAssertGreaterThan(before.height, 0)
        view.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0), replacementRange: insertion)
        let after = view.firstRect(forCharacterRange: view.markedRange(), actualRange: nil)
        XCTAssertEqual(after.midY, before.midY, accuracy: 3)
        XCTAssertEqual(view.foldFilter?.hidden.count, 2)
        view.unmarkText()
    }

    func testReopenedBodyRefreshWithoutDidChangeAndShorterReplacement() async throws {
        let view = try await editor("# A\nfirst\nmiddle\nlast\n# B\nend")
        let layout = try XCTUnwrap(view.textLayoutManager)
        let height = layout.usageBoundsForTextContainer.height
        view.folding?.performFold(.current)
        layout.ensureLayout(for: layout.documentRange)
        XCTAssertLessThan(layout.usageBoundsForTextContainer.height, height)
        let middle = (view.string as NSString).range(of: "middle")
        view.textStorage?.replaceCharacters(in: middle, with: "MIDDLE")
        XCTAssertNotNil(view.reopenedBody)
        guard await waitUntil(condition: { view.reopenedBody == nil }) else { return XCTFail("No deferred layout refresh") }
        layout.ensureLayout(for: layout.documentRange)
        XCTAssertEqual(layout.usageBoundsForTextContainer.height, height, accuracy: 1)
        view.invalidateReopenedBodyAfterEdit(10..<27)
        view.replaceDocumentTextWithoutUndo("x", selection: .init())
        XCTAssertNil(view.reopenedBody)
        view.invalidateReopenedBodyAfterEdit(10..<27)
        view.didChangeText()
        XCTAssertNil(view.reopenedBody)
        XCTAssertEqual(view.string, "x")
    }

    func testControlsAndKeyboardProtectTheFoldEdges() async throws {
        let view = try await editor(source)
        let folding = try XCTUnwrap(view.folding)
        let first = try XCTUnwrap(folding.state.model?.regions.first)
        let button = try XCTUnwrap(folding.buttons[first.id])
        XCTAssertTrue(button.isAccessibilityExpanded())
        XCTAssertLessThanOrEqual(button.frame.maxX, view.textContainerOrigin.x)
        XCTAssertTrue(button.accessibilityPerformPress())
        folding.updateButtons()
        XCTAssertFalse(button.isAccessibilityExpanded())
        XCTAssertEqual(view.foldFilter?.hidden, [first.body.utf16])
        XCTAssertFalse(view.undoManager!.canUndo)
        let before = NSRange(location: first.body.utf16.lowerBound - 1, length: 0)
        let after = NSRange(location: first.body.utf16.upperBound, length: 0)
        view.setSelectedRange(before)
        view.moveRight(nil)
        XCTAssertEqual(view.selectedRange(), after)
        view.moveLeft(nil)
        XCTAssertEqual(view.selectedRange(), before)
        view.moveDown(nil)
        XCTAssertTrue((after.location...after.location + 3).contains(view.selectedRange().location))
        view.moveUp(nil)
        XCTAssertLessThanOrEqual(view.selectedRange().location, before.location)
        XCTAssertEqual(view.foldFilter?.hidden, [first.body.utf16])
        view.setSelectedRange(before)
        view.deleteForward(nil)
        XCTAssertTrue(view.foldFilter?.hidden.isEmpty != false)
        XCTAssertEqual(view.string, source)
        folding.performFold(.current)
        view.setSelectedRange(after)
        view.deleteBackward(nil)
        XCTAssertEqual(view.string, source)
        XCTAssertTrue(view.foldFilter?.hidden.isEmpty != false)
        XCTAssertFalse(view.undoManager!.canUndo)
        folding.performFold(.all)
        XCTAssertEqual(view.foldFilter?.hidden.count, 3)
        folding.performFold(.none)
        XCTAssertNil(view.foldFilter)
        XCTAssertTrue(folding.state.closed.isEmpty)
        XCTAssertEqual(view.string, source)
    }

    func testCrossingSelectionCopiesSourceAndRejectsFirstDestructiveEdit() async throws {
        let view = try await editor(source)
        let folding = try XCTUnwrap(view.folding)
        let first = try XCTUnwrap(folding.state.model?.regions.first)
        let all = NSRange(location: 0, length: source.utf16.count)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for action in 0...3 {
            view.setSelectedRange(.init(location: 0, length: 0))
            folding.toggle(first.id)
            view.setSelectedRange(all)
            XCTAssertEqual(view.selectedRange(), all)
            XCTAssertEqual(view.foldFilter?.hidden, [first.body.utf16])
            board.clearContents()
            XCTAssertTrue(view.writeSelection(to: board, types: [.string]))
            XCTAssertEqual(board.string(forType: .string), source)
            switch action {
            case 0: view.insertText("X", replacementRange: all)
            case 1: view.deleteBackward(nil)
            case 2: view.cut(nil)
            default:
                board.clearContents()
                board.setString("X", forType: .string)
                view.paste(from: board)
            }
            XCTAssertEqual(view.string, source, "action \(action)")
            XCTAssertTrue(view.foldFilter?.hidden.isEmpty != false)
            XCTAssertFalse(view.undoManager!.canUndo)
        }
    }

    func testOnlyExistingBodiesStayHiddenAfterEditsAndReparse() async throws {
        let view = try await editor(source)
        let folding = try XCTUnwrap(view.folding)
        let first = try XCTUnwrap(folding.state.model?.regions.first)
        let last = try XCTUnwrap(folding.state.model?.regions.last)
        folding.toggle(first.id)
        folding.toggle(last.id)
        view.insertText("intro\n", replacementRange: NSRange(location: 0, length: 0))
        folding.state.update(id, source: view.string, dialect: .init(), editing: true)
        folding.sync()
        XCTAssertEqual(view.foldFilter?.hidden.first?.lowerBound, first.body.utf16.lowerBound + 6)
        await folding.state.pending?.value
        folding.sync()
        XCTAssertEqual(view.foldFilter?.hidden.count, 2)
        let marker = (view.string as NSString).range(of: "# B")
        view.insertText("B", replacementRange: marker)
        XCTAssertTrue(view.accessibilityValue()?.contains("visible") == true)
        folding.state.update(id, source: view.string, dialect: .init(), editing: true)
        await folding.state.pending?.value
        folding.sync()
        XCTAssertTrue(view.accessibilityValue()?.contains("visible") == true)
        XCTAssertFalse(view.accessibilityValue()?.contains("more") == true)
        XCTAssertEqual(view.foldFilter?.bodies.last?.id, last.id)
    }

    func testTypingAndReturnAtTheJoinRevealAndInsertOnce() async throws {
        for inserted in ["!", "\n"] {
            let view = try await editor(source)
            view.folding?.performFold(.current)
            view.setSelectedRange(NSRange(location: 3, length: 0))
            if inserted == "\n" { view.insertNewline(nil) }
            else { view.insertText(inserted, replacementRange: view.selectedRange()) }
            XCTAssertTrue(view.foldFilter?.hidden.isEmpty != false)
            XCTAssertEqual(view.string, "# A" + inserted + String(source.dropFirst(3)))
            view.undoManager?.undo()
            XCTAssertEqual(view.string, source)
        }
    }

    func testNestedListKeepsChildClosedWhenParentOpens() async throws {
        let text = "- parent\n  - child\n    - leaf\n- next"
        let view = try await editor(text)
        let folding = try XCTUnwrap(view.folding)
        let regions = try XCTUnwrap(folding.state.model?.regions)
        XCTAssertEqual(regions.count, 2)
        folding.performFold(.all)
        XCTAssertEqual(view.accessibilityValue(), "- parent\n- next")
        folding.performFold(.current)
        XCTAssertEqual(view.accessibilityValue(), "- parent\n  - child\n- next")
        view.setSelectedRange((text as NSString).range(of: "leaf"))
        XCTAssertEqual(view.accessibilityValue(), text)
    }

    func testEndOfDocumentAndDialectCommentBoundaries() async throws {
        let text = "# Title\n%%leading%%body%%trailing%%"
        let view = try await editor(text, dialect: .init(hidesComments: true))
        let end = NSRange(location: text.utf16.count, length: 0)
        view.setSelectedRange(end)
        view.folding?.performFold(.current)
        XCTAssertEqual(view.accessibilityValue(), "# Title\n")
        XCTAssertEqual(view.selectedRange().location, 7)
        view.moveRight(nil)
        XCTAssertEqual(view.selectedRange().location, 7)
        view.moveDown(nil)
        XCTAssertLessThanOrEqual(view.selectedRange().location, 7)
        XCTAssertEqual(view.foldFilter?.hidden.count, 1)
        view.setSelectedRange(end)
        XCTAssertEqual(view.accessibilityValue(), text)
        XCTAssertEqual(view.selectedRange(), end)
    }

    func testOverBudgetFoldAllLeavesTheSelectionAndAllFoldsAlone() async throws {
        let half = String(repeating: "line\n", count: LiveFoldFilter.limit / 2)
        let text = "# First\n" + half + "# Second\n" + half + "# Small\nend"
        let view = try await editor(text)
        let folding = try XCTUnwrap(view.folding)
        let regions = try XCTUnwrap(folding.state.model?.regions)
        XCTAssertEqual(regions.count, 3)
        let selection = (text as NSString).range(of: "line")
        view.setSelectedRange(selection)
        folding.performFold(.all)
        XCTAssertNil(view.foldFilter)
        XCTAssertTrue(folding.state.wanted.isEmpty)
        XCTAssertEqual(view.selectedRange(), selection)
        folding.toggle(regions[2].id)
        folding.performFold(.all)
        XCTAssertEqual(view.foldFilter?.hidden, [regions[2].body.utf16])
        XCTAssertEqual(folding.state.wanted, [regions[2].id])
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(notices.count, 2)
        XCTAssertEqual(notices.first, "Live can hide up to \(LiveFoldFilter.limit.formatted()) lines. Nothing was folded. Read can fold more.")
        XCTAssertEqual(notices.last, "Live can hide up to \(LiveFoldFilter.limit.formatted()) lines. Your current folds haven’t changed. Read can fold more.")
        XCTAssertEqual(view.string, text)
        XCTAssertFalse(view.undoManager!.canUndo)
    }

    func testLimitLeavesSavedAndOtherFoldsAlone() async throws {
        let text = "# Long\n" + String(repeating: "line\n", count: LiveFoldFilter.limit + 1) + "# Small\nend"
        let view = try await editor(text, saved: true)
        let folding = try XCTUnwrap(view.folding)
        let regions = try XCTUnwrap(folding.state.model?.regions)
        XCTAssertNil(view.foldFilter)
        XCTAssertFalse(folding.state.hasLiveFolds)
        XCTAssertEqual(folding.state.wanted.count, 2)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices.first?.hasSuffix("so this note is open here. Read still has your saved folds.") == true)
        folding.toggle(regions[1].id)
        folding.toggle(regions[0].id)
        XCTAssertEqual(view.foldFilter?.hidden, [regions[1].body.utf16])
        XCTAssertEqual(notices.count, 2)
        XCTAssertEqual(notices.last, "Live can hide up to \(LiveFoldFilter.limit.formatted()) lines. Your current folds haven’t changed. Read can fold more.")
        XCTAssertTrue(folding.state.hasLiveFolds)
        folding.performFold(.none)
        XCTAssertFalse(folding.state.hasLiveFolds)
        XCTAssertEqual(folding.state.wanted, [regions[0].id])
        XCTAssertNil(view.foldFilter)
    }
}

extension LiveFoldingInteractionTests: AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    func testLiveFoldMenuExcludesHTMLAndTracksLibraryRead() async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Shelf", rootPath: root.path)
        let note = DocumentID(libraryID: library.id, relativePath: "Note.md")
        let html = DocumentID(libraryID: library.id, relativePath: "Page.html")
        _ = try writeUTF8(source, to: note.relativePath, in: root)
        _ = try writeUTF8("<h1>Heading</h1><p>Body</p>", to: html.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: base, libraries: [library])
        defer { store.shutdownMonitoring() }
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()).environment(AppSceneCoordinator()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 520), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        store.openDocument(note, targetSlug: "a")
        await flushDocumentWork(store)
        guard await waitUntil(condition: {
            host.layoutSubtreeIfNeeded()
            let menu = FoldMenu(store: store, front: nil)
            return menu.all && menu.current
        }) else { return XCTFail("Missing Read commands") }
        XCTAssertEqual(store.sourceEditor.mode, .read)
        let read = FoldMenu(store: store, front: nil)
        XCTAssertTrue(read.current && !read.unfold)
        read.perform(.all)
        XCTAssertTrue(FoldMenu(store: store, front: nil).unfold)
        store.openDocument(html)
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.format, .html)
        let blocked = FoldMenu(store: store, front: nil)
        XCTAssertFalse(blocked.all || blocked.current || blocked.unfold)
    }

    func testReaderLiveReaderChangesAndSupersededParse() async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Shelf", rootPath: root.path)
        let document = DocumentID(libraryID: library.id, relativePath: "Long.md")
        let text = "# Long\n" + String(repeating: "a\n", count: LiveFoldFilter.limit + 1) + "# Small\nend"
        _ = try writeUTF8(text, to: document.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: base, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.openDocument(document, targetSlug: "long")
        await flushDocumentWork(store)
        let state = store.folds
        await state.pending?.value
        let regions = try XCTUnwrap(state.model?.regions)
        state.toggle(regions[0].id)
        let editor = store.sourceEditor
        editor.selectMode(.live)
        guard await waitUntil(condition: { editor.isEditing }) else { return XCTFail() }
        await state.pending?.value
        let view = try await self.editor(text)
        let live = LiveFolding(view: view, state: state, documentID: document) { [weak self] in self?.notices.append($0) }
        view.folding = live
        live.sync()
        XCTAssertNil(view.foldFilter)
        XCTAssertEqual(notices.count, 1)
        live.toggle(regions[1].id)
        XCTAssertEqual(view.foldFilter?.hidden, [regions[1].body.utf16])
        state.update(document, source: "temporary", dialect: .init(), editing: true)
        let stale = state.pending
        editor.returnToReader()
        guard await waitUntil(condition: { !editor.isEditing }) else { return XCTFail() }
        await stale?.value
        await state.pending?.value
        XCTAssertFalse(state.isUsingEditor)
        XCTAssertEqual(state.closed, Set(regions.map(\.id)))
        XCTAssertEqual(store.closedFolds(for: document), state.closed)
        state.toggle(regions[1].id)
        XCTAssertEqual(state.closed, [regions[0].id])
        _ = await editor.flushPendingDraft()
    }

    func testMountedLiveSourceAndJumpShareFoldsWithoutDirtyingTheNote() async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Shelf", rootPath: root.path)
        let document = DocumentID(libraryID: library.id, relativePath: "Test.md")
        let url = try writeUTF8(source, to: document.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: base, libraries: [library])
        defer { store.shutdownMonitoring() }
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()).environment(AppSceneCoordinator()))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 380, height: 520), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = host
        defer { window.contentView = nil }
        store.openDocument(document)
        await flushDocumentWork(store)
        await store.presentDefaultMarkdownMode()
        let editor = store.sourceEditor
        guard await waitUntil(condition: {
            host.layoutSubtreeIfNeeded()
            return editor.readingPosition.view?.folding?.buttons.count == 3
        }) else { return XCTFail("Missing Live controls") }
        let view = try XCTUnwrap(editor.readingPosition.view)
        view.folding?.performFold(.current)
        XCTAssertEqual(view.foldFilter?.hidden.count, 1)
        XCTAssertFalse(editor.session.hasUnsavedChanges)
        XCTAssertFalse(view.undoManager?.canUndo == true)
        editor.selectMode(.source)
        guard await waitUntil(condition: { host.layoutSubtreeIfNeeded(); return view.livePreview == nil }) else { return XCTFail() }
        XCTAssertNil(view.foldFilter)
        XCTAssertEqual(view.accessibilityValue(), source)
        editor.selectMode(.live)
        guard await waitUntil(condition: { host.layoutSubtreeIfNeeded(); return view.foldFilter?.hidden.count == 1 }) else { return XCTFail("Live fold was not restored") }
        let match = (source as NSString).range(of: "secret")
        editor.readingPosition.reveal(EditorSelection(match))
        guard await waitUntil(condition: { store.folds.closed.isEmpty }) else { return XCTFail("Hidden jump remained closed") }
        XCTAssertEqual(view.string, source)
        XCTAssertFalse(editor.session.hasUnsavedChanges)
        XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
        editor.returnToReader()
        _ = await editor.flushPendingDraft()
    }
}
