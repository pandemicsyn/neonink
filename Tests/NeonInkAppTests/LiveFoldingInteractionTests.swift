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
        XCTAssertEqual(view.foldFilter?.hidden.count, 2)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, source)
        view.undoManager?.redo()
        XCTAssertEqual(view.string, revised)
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
            XCTAssertTrue(view.writeSelection(to: board, types: [.string]))
            XCTAssertTrue(board.string(forType: .string)?.contains("secret") == true)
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
        XCTAssertTrue(notices.allSatisfy { $0.contains("Read") })
        XCTAssertEqual(view.string, text)
        XCTAssertFalse(view.undoManager!.canUndo)
    }

    func testLimitLeavesSavedAndOtherFoldsAlone() async throws {
        let text = "# Long\n" + String(repeating: "line\n", count: LiveFoldFilter.limit + 1) + "# Small\nend"
        let view = try await editor(text, saved: true)
        let folding = try XCTUnwrap(view.folding)
        let regions = try XCTUnwrap(folding.state.model?.regions)
        XCTAssertNil(view.foldFilter)
        XCTAssertEqual(folding.state.wanted.count, 2)
        XCTAssertEqual(notices.count, 1)
        folding.toggle(regions[1].id)
        folding.toggle(regions[0].id)
        XCTAssertEqual(view.foldFilter?.hidden, [regions[1].body.utf16])
        XCTAssertEqual(notices.count, 2)
        folding.performFold(.none)
        XCTAssertEqual(folding.state.wanted, [regions[0].id])
        XCTAssertNil(view.foldFilter)
    }
}

extension LiveFoldingInteractionTests: AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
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
