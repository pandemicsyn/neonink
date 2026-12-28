import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import SwiftUI
import XCTest

/// A notice must take space from the editor, never push the workspace out of
/// the window. The split view sizes each column at narrow widths as well.
@MainActor
final class WorkspaceNoticeLayoutTests: XCTestCase, BoolWaitUntilTestSupport {
    func testLiveFoldLimitNoticesKeepEveryColumnInTheWindow() async throws {
        let section = { (n: Int) in "## Section \(n)\n\n" + (1...1_560).map { "Line \($0) of section \(n)." }.joined(separator: "\n") }
        let source = "# Over the limit\n\nText above.\n\n" + (1...4).map(section).joined(separator: "\n\n")
        var shifts: [Int: CGFloat] = [:]
        for width in [1_240, 920] {
            try await withWorkspace(source, width: CGFloat(width)) { store, window in
                let editor = try XCTUnwrap(self.editor(in: window))
                try await self.expectWorkspaceColumns(in: window)
                let before = self.columns(in: window)
                let top = self.top(of: editor)

                let folding = try XCTUnwrap(editor.folding)
                folding.performFold(.all)
                let declined = try XCTUnwrap(store.statusBanner?.message)
                XCTAssertTrue(declined.hasSuffix("Nothing was folded. Read can fold more."))
                shifts[width] = try await self.expectNotice("Fold All at \(width)", in: window, columns: before, editor: editor, top: top)

                store.banners.dismissBanner()
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return self.top(of: editor) == top
                }) else { return XCTFail("The editor did not return at \(width)") }

                // Read has no limit, so its choices can exceed Live’s.
                store.sourceEditor.selectMode(.read)
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return store.folds.reader != nil && store.folds.model != nil && !store.folds.isUsingEditor
                }) else { return XCTFail("Read did not mount") }
                store.folds.foldAll()
                store.sourceEditor.selectMode(.live)
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return store.statusBanner?.message.hasSuffix("Read still has your saved folds.") == true
                }) else { return XCTFail("No message for saved folds") }
                let reopened = try XCTUnwrap(self.editor(in: window))
                _ = try await self.expectNotice("saved folds at \(width)", in: window, columns: before, editor: reopened, top: top)

                store.banners.dismissBanner()
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return self.top(of: reopened) == top
                }) else { return XCTFail("The editor did not return from Read at \(width)") }
                store.showBanner(String(repeating: "This library is inside a folder you already added. ", count: 5), kind: .warning)
                _ = try await self.expectNotice("long warning at \(width)", in: window, columns: before, editor: reopened, top: top)
            }
        }
        // The message wraps in the narrower column instead of being cut off.
        XCTAssertGreaterThan(shifts[920] ?? 0, shifts[1_240] ?? .infinity)
    }

    func testLimitNoticeOffersReadAtTheSameParagraph() async throws {
        let section = { (n: Int) in "## Section \(n)\n\n" + (1...1_560).map { "Line \($0) of section \(n).\n" }.joined(separator: "\n") }
        let source = "# Over the limit\n\n" + (1...2).map(section).joined(separator: "\n\n")
        for (width, inspector) in [(CGFloat(920), false), (1_240, true)] {
            try await withWorkspace(source, width: width) { store, window in
                store.showOutline = inspector
                for _ in 0..<15 { try await Task.sleep(for: .milliseconds(20)); window.contentView?.layoutSubtreeIfNeeded() }
                let editor = try XCTUnwrap(self.editor(in: window))
                let folding = try XCTUnwrap(editor.folding)
                editor.scrollRangeToVisible((source as NSString).range(of: "Line 700 of section 1."))
                for _ in 0..<5 { try await Task.sleep(for: .milliseconds(20)); window.contentView?.layoutSubtreeIfNeeded() }
                let top = self.top(of: editor)
                folding.performFold(.all)
                let banner = try XCTUnwrap(store.statusBanner)
                XCTAssertEqual(banner.action?.title, "Switch to Read")
                for _ in 0..<8 { try await Task.sleep(for: .milliseconds(20)); window.contentView?.layoutSubtreeIfNeeded() }

                let content = try XCTUnwrap(window.contentView)
                let pane = self.frame(try XCTUnwrap(editor.enclosingScrollView))
                // SwiftUI backs each focusable control with a view of the same size.
                // The notice runs above the inspector too.
                let noticeControls: @MainActor () -> [NSRect] = {
                    let notice = NSRect(x: pane.minX, y: 52, width: width - pane.minX, height: self.top(of: editor) - top)
                    return self.descendants(content).filter { String(describing: type(of: $0)).contains("FocusRing") }.map(self.frame).filter { notice.contains($0) }
                }
                let controls = noticeControls()
                guard controls.count == 2 else { return XCTFail("Switch to Read and close at \(width): \(controls)") }
                XCTAssertTrue(controls.contains { $0.width > 80 && $0.height >= 18 }, "\(controls)")
                XCTAssertTrue(controls.contains { $0.width == 22 }, "\(controls)")
                XCTAssertFalse(controls[0].intersects(controls[1]))

                // Closing the notice leaves everything alone.
                window.alphaValue = 0
                window.orderBack(nil)
                content.layoutSubtreeIfNeeded()
                try self.click(XCTUnwrap(noticeControls().first { $0.width == 22 }), in: window)
                let closed = await self.waitUntil(timeout: 1) { store.statusBanner == nil }
                XCTAssertTrue(closed, "Dismiss notification at \(width)")
                XCTAssertEqual(store.sourceEditor.mode, .live)
                XCTAssertTrue(store.folds.closed.isEmpty)
                XCTAssertNil(editor.foldFilter)
                XCTAssertEqual(editor.string, source)

                let line = (source as NSString).range(of: "Line 700 of section 1.").location
                XCTAssertEqual(CGFloat(try XCTUnwrap(store.sourceEditor.readingPosition.offsetIfCaretIsOffscreen())), CGFloat(line), accuracy: 1_000)
                let returned = await self.waitUntil {
                    content.layoutSubtreeIfNeeded()
                    return self.top(of: editor) == top
                }
                XCTAssertTrue(returned)
                folding.performFold(.all)
                let repeated = try XCTUnwrap(store.statusBanner)
                XCTAssertNotEqual(repeated.id, banner.id)
                for _ in 0..<8 { try await Task.sleep(for: .milliseconds(20)); content.layoutSubtreeIfNeeded() }
                try self.click(XCTUnwrap(noticeControls().first { $0.width > 80 }, "Switch to Read at \(width)"), in: window)
                guard await self.waitUntil(timeout: 5, condition: {
                    content.layoutSubtreeIfNeeded()
                    return store.sourceEditor.mode == .read && self.visibleReaderText(in: window).contains("Line 700 of section 1.")
                }) else { return XCTFail("Read opened somewhere else at \(width): \(self.visibleReaderText(in: window).prefix(200))") }
                XCTAssertTrue(store.folds.closed.isEmpty)
                // A notice left on screen can’t act on another mode.
                repeated.action?.perform()
                XCTAssertEqual(store.sourceEditor.mode, .read)
            }
        }
    }

    func testReadOpensDeepInANoteThatKeepsAFold() async throws {
        // Lines in a section join into one tall paragraph in Read.
        let section = { (n: Int) in "## Section \(n)\n" + (1...24).map { "Line \($0) of section \(n), plain text for scrolling." }.joined(separator: "\n") }
        let source = "# Over the limit\n\nText above the sections.\n\n" + (1...240).map(section).joined(separator: "\n\n") + "\n"
        let line = (source as NSString).range(of: "Line 18 of section 139,")
        for (caretIsVisible, keepsFold) in [(true, true), (false, true), (true, false), (false, false)] {
            try await withWorkspace(source, width: 1_120) { store, window in
                @MainActor func settle(_ turns: Int) async throws {
                    for _ in 0..<turns {
                        try await Task.sleep(for: .milliseconds(20))
                        window.contentView?.layoutSubtreeIfNeeded()
                    }
                }
                let editor = try XCTUnwrap(self.editor(in: window))
                let folding = try XCTUnwrap(editor.folding)
                let regions = try XCTUnwrap(folding.state.model?.regions)
                if keepsFold { folding.toggle(regions[1].id) }
                let saved = store.folds.closed
                XCTAssertEqual(saved, keepsFold ? [regions[1].id] : [])
                if caretIsVisible { editor.setSelectedRange(NSRange(location: line.location + 19, length: 0)) }
                editor.scrollRangeToVisible(line)
                try await settle(15)
                folding.performFold(.all)
                let action = try XCTUnwrap(store.statusBanner?.action)
                XCTAssertEqual(store.sourceEditor.readingPosition.offsetIfCaretIsOffscreen() == nil, caretIsVisible)
                action.perform()
                // The settle after this leaves time for a render at the new width.
                let ready = await self.waitUntil(timeout: 10) {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return !store.sourceEditor.isEditing && store.folds.model != nil && store.folds.reader != nil
                }
                XCTAssertTrue(ready)
                try await settle(20)
                let shown = self.visibleReaderText(in: window)
                XCTAssertTrue(shown.contains("Line 18 of section 139,"), "caret visible: \(caretIsVisible), fold: \(keepsFold), \(shown.prefix(200))")
                XCTAssertEqual(store.folds.closed, saved)
                // A later render, such as a new width or theme, keeps the place.
                let request = store.scrollRequestRevision
                store.reRenderPreservingAnchor()
                let rendered = await self.waitUntil(timeout: 10) { store.scrollRequestRevision > request }
                XCTAssertTrue(rendered)
                try await settle(20)
                XCTAssertEqual(self.visibleReaderText(in: window), shown)
            }
        }
    }

    func testAReaderJumpReplacesTheWaitingRequest() async throws {
        try await withWorkspace("# One\n\nText.\n\n## Two\n\nMore.\n", width: 920) { store, _ in
            store.sourceEditor.returnToReader()
            let read = await self.waitUntil(timeout: 10) { !store.sourceEditor.isEditing && store.renderedDocument != nil }
            XCTAssertTrue(read)
            let rendered = try XCTUnwrap(store.renderedDocument)
            let id = try XCTUnwrap(store.currentDocumentID)
            let back = NavigationEntry(documentID: id, anchor: nil, mode: .read, revision: store.currentDocumentRevision, selection: NSRange(location: 0, length: 3))
            // A finished render advances the revision and can move the target.
            store.passageSelection.returningSelection = back
            store.pendingScrollTarget = .characterOffset(0)
            store.find.advanceScrollRevision(preservingFind: false)
            store.readerDidJump(to: 6, lineY: 24, in: rendered)
            guard case .anchor(let anchor) = store.pendingScrollTarget else { return XCTFail("The jump wasn't kept") }
            XCTAssertEqual(anchor.characterOffset, 6)
            XCTAssertNil(store.passageSelection.returningSelection)
        }
    }

    func testLimitNoticeLeavesWithItsEditor() async throws {
        let source = "# Long\n\n" + String(repeating: "line\n", count: LiveFoldFilter.limit + 2)
        try await withWorkspace(source, width: 920) { store, window in
            let folding = try XCTUnwrap(self.editor(in: window)?.folding)
            folding.performFold(.all)
            XCTAssertNotNil(store.statusBanner?.action)
            store.sourceEditor.selectMode(.source)
            let gone = await self.waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                return store.statusBanner == nil
            }
            XCTAssertTrue(gone)
        }
    }

    func testARetainedLimitActionLeavesSourceAndOtherNotesAlone() async throws {
        let source = "# Long\n\n" + String(repeating: "line\n", count: LiveFoldFilter.limit + 2)
        try await withWorkspace(source, width: 920, other: "# Other\n\nStill in Live.\n") { store, window in
            @MainActor func settle() async throws {
                for _ in 0..<10 {
                    try await Task.sleep(for: .milliseconds(20))
                    window.contentView?.layoutSubtreeIfNeeded()
                }
            }
            // A new editor declines quietly until it has read the headings.
            @MainActor func foldPastTheLimit() async throws -> StatusBanner.Action {
                let declined = await self.waitUntil {
                    window.contentView?.layoutSubtreeIfNeeded()
                    self.editor(in: window)?.folding?.performFold(.all)
                    return store.statusBanner?.action != nil
                }
                XCTAssertTrue(declined)
                return try XCTUnwrap(store.statusBanner?.action)
            }
            let long = try XCTUnwrap(store.currentDocumentID)
            let fromSource = try await foldPastTheLimit()
            store.sourceEditor.selectMode(.source)
            let withdrawn = await self.waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                return store.statusBanner == nil && store.sourceEditor.mode == .source
            }
            XCTAssertTrue(withdrawn)
            XCTAssertTrue(store.sourceEditor.isEditing)
            fromSource.perform()
            try await settle()
            XCTAssertEqual(store.sourceEditor.mode, .source)
            XCTAssertEqual(store.currentDocumentID, long)

            store.sourceEditor.selectMode(.live)
            let live = await self.waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                return store.sourceEditor.mode == .live && store.folds.liveCount == 0 && self.editor(in: window)?.folding != nil
            }
            guard live else { return XCTFail("Live did not reopen") }
            let fromLongNote = try await foldPastTheLimit()
            let other = DocumentID(libraryID: long.libraryID, relativePath: "Other.md")
            store.openDocument(other)
            await self.flushDocumentWork(store)
            if store.sourceEditor.mode != .live { store.sourceEditor.selectMode(.live) }
            let opened = await self.waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                return store.loadedDocument?.id == other && store.sourceEditor.mode == .live && store.sourceEditor.isEditing
                    && self.editor(in: window)?.string.contains("Still in Live.") == true
            }
            guard opened else { return XCTFail("The other note did not open in Live") }
            fromLongNote.perform()
            try await settle()
            XCTAssertEqual(store.currentDocumentID, other)
            XCTAssertEqual(store.sourceEditor.mode, .live)
        }
    }

    private func visibleReaderText(in window: NSWindow) -> String {
        guard let view = window.contentView.map(descendants)?.lazy.compactMap({ $0 as? NeonInkTextView }).first,
              let manager = view.layoutManager, let container = view.textContainer else { return "" }
        let rect = view.visibleRect.offsetBy(dx: -view.textContainerOrigin.x, dy: -view.textContainerOrigin.y)
        let glyphs = manager.glyphRange(forBoundingRect: rect, in: container)
        return (view.string as NSString).substring(with: manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
    }

    private func expectNotice(_ step: String, in window: NSWindow, columns: [NSRect], editor: MarkdownSourceTextView, top: CGFloat, line: UInt = #line) async throws -> CGFloat {
        let appeared = await waitUntil(timeout: 3) {
            window.contentView?.layoutSubtreeIfNeeded()
            return self.top(of: editor) != top
        }
        XCTAssertTrue(appeared, "\(step): no notice", line: line)
        // Let the split view finish measuring before checking the columns.
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(self.columns(in: window), columns, "\(step): columns moved", line: line)
        let shift = self.top(of: editor) - top
        XCTAssertTrue((25...130).contains(shift), "\(step): the message should sit above the editor, moved \(shift)", line: line)
        return shift
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

    private func editor(in window: NSWindow) -> MarkdownSourceTextView? {
        window.contentView.map(descendants)?.lazy.compactMap { $0 as? MarkdownSourceTextView }.first
    }

    private func frame(_ view: NSView) -> NSRect {
        guard let content = view.window?.contentView else { return .null }
        let rect = content.convert(view.bounds, from: view)
        return content.isFlipped ? rect : NSRect(x: rect.minX, y: content.bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    private func top(of editor: MarkdownSourceTextView) -> CGFloat {
        editor.enclosingScrollView.map { round(frame($0).minY) } ?? -.infinity
    }

    /// Clicks the middle of a control measured by `frame(_:)`, which counts down from the top.
    private func click(_ control: NSRect, in window: NSWindow) throws {
        let content = try XCTUnwrap(window.contentView)
        let y = content.isFlipped ? control.midY : content.bounds.height - control.midY
        let point = content.convert(NSPoint(x: control.midX, y: y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
            )))
        }
    }

    private func arrangedColumns(in window: NSWindow) -> [NSRect] {
        let views = window.contentView.map(descendants) ?? []
        guard let split = views.lazy.compactMap({ $0 as? NSSplitView }).first else { return [] }
        return split.arrangedSubviews.filter { !$0.isHidden && $0.frame.width > 0 }.map { frame($0).integral }
    }

    /// Later checks only compare columns with this baseline, so it has to be right.
    private func expectWorkspaceColumns(in window: NSWindow, line: UInt = #line) async throws {
        let bounds = try XCTUnwrap(window.contentView).bounds
        var previous: [NSRect] = []
        var stable = 0
        let settled = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let columns = self.arrangedColumns(in: window)
            stable = columns.count == 3 && columns == previous ? stable + 1 : 0
            previous = columns
            return stable >= 5
        }
        XCTAssertTrue(settled, "Expected the sidebar, list and reader: \(previous)", line: line)
        for (name, column) in zip(["sidebar", "list", "reader"], previous) {
            XCTAssertTrue(bounds.contains(column), "\(name) leaves the window: \(column)", line: line)
        }
        XCTAssertEqual(previous.map(\.minX), previous.map(\.minX).sorted(), line: line)
    }

    /// The hosting view inside each split item carries that column’s content.
    private func columns(in window: NSWindow) -> [NSRect] {
        let views = window.contentView.map(descendants) ?? []
        guard let split = views.lazy.compactMap({ $0 as? NSSplitView }).first else { return [] }
        return split.arrangedSubviews.filter { !$0.isHidden && $0.frame.width > 0 }.flatMap { [$0] + $0.subviews }.map { frame($0).integral }
    }

    private func withWorkspace(_ source: String, width: CGFloat, other: String? = nil, check: @MainActor (AppStore, NSWindow) async throws -> Void) async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Notes", isDirectory: true)
        _ = try writeUTF8(source, to: "Over the limit.md", in: root)
        if let other { _ = try writeUTF8(other, to: "Other.md", in: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        let host = NSHostingView(rootView: MainContentView(
            store: store, coordinator: AppSceneCoordinator(), initialSettingsTab: nil,
            reviewDraftSession: ReviewInspectorDraftSession(), onEnsureDelegateConfigured: {}
        ))
        host.sizingOptions = []
        let bounds = NSRect(x: -4_000, y: -4_000, width: width, height: 800)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false

        func closeWorkspace() async {
            store.banners.dismissBanner()
            window.contentView = nil
            window.close()
            store.sourceEditor.selectMode(.read)
            _ = await store.sourceEditor.flushPendingDraft()
            await shutdownAppStore(store)
        }

        do {
            let library = try XCTUnwrap(store.addLibrary(url: root))
            window.contentView = host
            store.openDocument(DocumentID(libraryID: library.id, relativePath: "Over the limit.md"))
            await flushDocumentWork(store)
            let ready = await waitUntil {
                host.layoutSubtreeIfNeeded()
                return store.folds.liveCount == 0 && self.editor(in: window)?.folding != nil
            }
            if ready {
                // Measure the baseline with the same layout pass as the notices.
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await check(store, window)
            } else {
                XCTFail("Live did not open")
            }
        } catch {
            await closeWorkspace()
            throw error
        }
        await closeWorkspace()
    }
}
