import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkKit
@testable import NeonInkRendering
import QuartzCore
import SwiftUI
import XCTest

@MainActor
final class AppEditorControllerTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport, SelectableReaderTestSupport {
    func testCancellingRenderOnWhatsNewResizeStopsDetachedWorker() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Missing state would start the welcome flow.
        try PersistenceStore(fileURL: root.appendingPathComponent("state.json")).save(AppStateSnapshot())
        let store = try makeStore(appSupportDir: root).store
        let url = try writeUTF8("# Release notes", to: "releases.md", in: root)
        let loaded = try WhatsNewReleaseNotes.loadDocument(from: url)
        store.whatsNewDocument = loaded
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let (release, gate) = AsyncStream.makeStream(of: Void.self)
        defer { gate.finish() }
        store.startWhatsNewRender(for: loaded, contentWidth: 600) { _, _, _, _ in
            signal.finish()
            for await _ in release {}
            XCTAssertTrue(Task.isCancelled)
            return .empty
        }
        let first = try XCTUnwrap(store.whatsNewRenderTask)
        for await _ in started {}
        XCTAssertTrue(store.isWhatsNewRenderPending)
        store.startWhatsNewRender(for: loaded, contentWidth: 400)
        gate.finish()
        await first.value
        await store.whatsNewRenderTask?.value
        XCTAssertNotNil(store.currentRenderedWhatsNewDocument(for: loaded))
        XCTAssertFalse(store.isWhatsNewRenderPending)
        store.startWhatsNewRender(for: loaded, contentWidth: 500)
        XCTAssertFalse(store.isWhatsNewRenderPending, "Keep the existing render visible during resize")
        await store.whatsNewRenderTask?.value
        store.whatsNewDocument = LoadedDocument(id: loaded.id, fileURL: url, format: .markdown,
                                                fileSizeBytes: 1, sourceText: "?", isTruncatedExcerpt: false,
                                                parsedDocument: nil, outline: [], fallbackReason: .invalidUTF8, parseDiagnostics: [])
        XCTAssertFalse(store.isWhatsNewRenderPending)
    }

    func testPassiveRefreshKeepsComparisonAndFailedRefreshKeepsDocument() async throws {
        let root = try makeTempDirectory()
        let support = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: support)
        }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        let url = try writeUTF8("Original", to: id.relativePath, in: root)
        let store = try makeStore(appSupportDir: support, libraries: [library]).store
        await openAndLoad(id, in: store)
        let original = try XCTUnwrap(store.currentDocumentRevision)
        try writeUTF8("Revised", to: id.relativePath, in: root)
        store.reloadCurrentDocumentPreservingAnchor(for: id)
        await flushDocumentWork(store)
        let revised = try XCTUnwrap(store.currentDocumentRevision)
        XCTAssertNotEqual(original, revised)
        XCTAssertEqual(store.currentDocumentComparison?.priorText, "Original")
        XCTAssertEqual(store.currentDocumentComparison?.detectedWhileOpen, true)
        try FileManager.default.removeItem(at: url)
        store.reloadCurrentDocumentPreservingAnchor(for: id)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentRevision, revised)
        XCTAssertEqual(store.loadedDocument?.sourceText, "Revised")
        XCTAssertEqual(store.currentDocumentComparison?.priorRevision, original)
    }

    // MARK: - Live Preview

    /// Opt in with NEONINK_LIVE_BENCH=1 and a release test build. Includes
    /// the mounted workspace, MarkdownEditorSession bindings and native layout.
    func testLiveWorkspaceTypingBenchmark() async throws {
        let workload = ProcessInfo.processInfo.environment["NEONINK_LIVE_BENCH"]
        let scale = workload == "scale" || workload == "below"
        let includeTables = workload == "tables" || scale
        guard workload == "1" || workload == "burst" || includeTables else {
            throw XCTSkip("Opt-in Live Preview release benchmark.")
        }
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 940, height: 650), styleMask: .borderless,
                            backing: .buffered, defer: false)
        panel.contentView = host
        defer { panel.contentView = nil }
        let paragraph = String(repeating: "A *quiet* **night** at the café. See [the plan](plan.md) before leaving. ", count: 8) + "\n\n"
        let environment = ProcessInfo.processInfo.environment
        let budgetBytes = DocumentLoader.defaultMaxRenderBytes
        // Keep the note size fixed. Never silently downsize a requested table.
        guard let rows = Int(environment["NEONINK_LIVE_TABLE_ROWS"] ?? "4"),
              let columns = Int(environment["NEONINK_LIVE_TABLE_COLUMNS"] ?? "3"),
              rows >= 4, columns >= 3, rows <= budgetBytes / columns else {
            return XCTFail("Use at least four rows and three columns within the document size budget.")
        }
        let extraHeaders = (3..<columns).map { "C\($0) | " }.joined()
        let extraDivider = String(repeating: "--- | ", count: columns - 3)
        let extraValues = String(repeating: "8 | ", count: columns - 3)
        // Match the destination above and below so revealing a long paragraph
        // of Markdown doesn't inflate the cost of leaving through the bottom.
        let destination = "Camera settings"
        let suffix = workload == "below" ? "\n\(destination)\n\n" : "\n"
        var table = """
        \(destination)

        | Lens | Notes | \(extraHeaders)ISO |
        | :--- | :---: | \(extraDivider)---: |
        | 20 mm | Long exposure under a bright moon over the **ridge** | \(extraValues)1600 |
        | 35 mm | Before sunrise | \(extraValues)2000 |
        | 50 mm | Waterfalls | \(extraValues)1200 |
        | 70 mm | First light | \(extraValues)0400 |

        """
        if includeTables {
            for row in 4..<rows {
                table += scale ? "| 35 mm | At the lagoon \(row) | \(extraValues)0800 |\n" : "| 35 mm | Evening at the lagoon | \(extraValues)0800 |\n"
                guard table.utf8.count <= budgetBytes else { return XCTFail("Table exceeds the document size budget.") }
            }
            guard (scale ? 1 : 3) * (table.utf8.count + suffix.utf8.count + paragraph.utf8.count) <= budgetBytes else {
                return XCTFail("Requested fixture exceeds the document size budget. Use scale for one table.")
            }
        }
        // A wide grid can also contain a C1600 header.
        let fixture = table as NSString
        let iso = fixture.range(of: "| 1600 |")
        guard iso.location != NSNotFound else { return XCTFail("Missing first ISO cell") }
        let cell = iso.location + 2
        XCTAssertTrue(fixture.substring(with: fixture.lineRange(for: iso)).hasPrefix("| 20 mm |"))
        for size in scale ? [2048] : [50, 500, 2048] {
            let id = DocumentID(libraryID: library.id, relativePath: "\(size).md")
            let targets = scale ? [0.0] : [0.0, 0.5, 0.85]
            let insert = includeTables ? table + suffix : ""
            let budget = size * 1024 - targets.count * insert.utf8.count
            let count = budget / paragraph.utf8.count
            guard count >= targets.count else { continue }
            var parts = [String](repeating: paragraph, count: count)
            var positions = [Int]()
            for fraction in targets {
                let index = Int(Double(count) * fraction)
                positions.append(index * paragraph.utf16.count + positions.count * insert.utf16.count)
                parts[index] = insert + paragraph
            }
            let source = parts.joined()
            XCTAssertLessThanOrEqual(source.utf8.count, size * 1024)
            let length = source.utf16.count
            try writeUTF8(source, to: id.relativePath, in: root)
            let opened = CACurrentMediaTime()
            store.openDocument(id)
            let visible = await waitUntil(timeout: 20) {
                host.layoutSubtreeIfNeeded()
                return store.sourceEditor.mode == .live && store.sourceEditor.session.documentID == id
                    && sourceView(host)?.textStorage?.length == length
            }
            guard visible else { return XCTFail("Editor failed to appear") }
            let view = try XCTUnwrap(sourceView(host))
            panel.makeFirstResponder(view)
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.visibleRect))
            func display() {
                host.layoutSubtreeIfNeeded()
                view.textLayoutManager?.textViewportLayoutController.layoutViewport()
                view.cacheDisplay(in: view.visibleRect, to: bitmap)
            }
            display()
            print("Open \(size) KiB to first Live draw \((CACurrentMediaTime() - opened) * 1000) ms")
            await flushDocumentWork(store)
            // Isolate file switching from the previous note's undo stack and
            // pending editor work when comparing first-draw costs.
            if ProcessInfo.processInfo.environment["NEONINK_LIVE_OPEN_ONLY"] == "1" { continue }
            if workload == "below" {
                try measureExitBelowTable(table: table as NSString, rows: rows, view: view, display: display)
                XCTAssertEqual(store.sourceEditor.text, source)
                continue
            }
            for mode in [MarkdownWorkspaceMode.live, .source] {
                store.sourceEditor.selectMode(mode)
                let ready = await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return (view.livePreview != nil) == (mode == .live)
                }
                XCTAssertTrue(ready)
                var times = [Double]()
                var edits = [Double]()
                var layouts = [Double]()
                var entries = [Double]()
                var exits = [Double]()
                var cachedExits = [Double]()
                for start in positions {
                    let selection = NSRange(location: start + (includeTables ? cell : 2), length: 0)
                    if includeTables, let preview = view.livePreview {
                        let header = start + (table as NSString).range(of: "| Lens").location
                        let outside = NSRange(location: start, length: 0)
                        view.setSelectedRange(outside)
                        view.scrollRangeToVisible(outside)
                        display()
                        // Seeking far into a note can take several viewport
                        // passes as estimated paragraph heights settle. Exclude
                        // the seek and require the first row in every sample.
                        for _ in 0..<4 {
                            let first = try XCTUnwrap(preview.glyphRect(at: header))
                            let y = first.minY - view.visibleRect.minY
                            if (0...160).contains(y) { break }
                            view.scroll(NSPoint(x: 0, y: max(0, first.minY - 80)))
                            display()
                        }
                        let cycles = scale ? 40 : 20
                        for step in 0..<cycles {
                            try autoreleasepool {
                                let frame = try XCTUnwrap(preview.glyphRect(at: header))
                                guard frame.height > 100, view.visibleRect.contains(NSPoint(x: frame.midX, y: frame.minY + 48)) else {
                                    return XCTFail("Table at \(header) outside viewport on step \(step). Grid \(frame), viewport \(view.visibleRect)")
                                }
                                let begin = CACurrentMediaTime()
                                view.setSelectedRange(selection)
                                display()
                                entries.append((CACurrentMediaTime() - begin) * 1000)
                                let revealed = try XCTUnwrap(preview.glyphRect(at: header))
                                XCTAssertLessThan(revealed.height, 100)
                                XCTAssertTrue(view.visibleRect.intersects(revealed))
                                // Each exit includes a fresh layout for newly edited content.
                                let value = step == cycles - 1 ? "1600" : String(5000 + entries.count)
                                let edited = NSRange(location: selection.location, length: 4)
                                view.insertText(value, replacementRange: edited)
                                XCTAssertEqual(view.textStorage?.mutableString.substring(with: edited), value)
                                display()
                                let end = CACurrentMediaTime()
                                view.setSelectedRange(outside)
                                display()
                                exits.append((CACurrentMediaTime() - end) * 1000)
                                view.setSelectedRange(selection)
                                display()
                                let cached = CACurrentMediaTime()
                                view.setSelectedRange(outside)
                                display()
                                cachedExits.append((CACurrentMediaTime() - cached) * 1000)
                            }
                        }
                        if scale {
                            try measureTableScroll(rows: rows, sourceEnd: table.utf16.count, view: view, display: display)
                        }
                    }
                    view.setSelectedRange(selection)
                    view.scrollRangeToVisible(selection)
                    display()
                    for operation in 0..<(scale ? 126 : 42) {
                        let step = operation % 42
                        autoreleasepool {
                            let start = CACurrentMediaTime()
                            if workload != "1" ? (step < 21) : step.isMultiple(of: 2) {
                                view.insertText("x", replacementRange: view.selectedRange())
                            } else {
                                view.deleteBackward(nil)
                            }
                            let edited = CACurrentMediaTime()
                            host.layoutSubtreeIfNeeded()
                            let laidOut = CACurrentMediaTime()
                            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
                            view.cacheDisplay(in: view.visibleRect, to: bitmap)
                            if step >= 2 {
                                times.append((CACurrentMediaTime() - start) * 1000)
                                edits.append((edited - start) * 1000)
                                layouts.append((laidOut - edited) * 1000)
                            }
                            // Balanced edits end at the same text even when every one is ignored.
                            if step == 0 || step == 20 {
                                let inserted = workload != "1" ? step + 1 : 1
                                XCTAssertEqual(view.textStorage?.length, length + inserted)
                                XCTAssertEqual(view.selectedRange().location, selection.location + inserted)
                                XCTAssertEqual(store.sourceEditor.text, view.string)
                            }
                        }
                    }
                    XCTAssertEqual(view.selectedRange(), selection)
                    XCTAssertEqual(store.sourceEditor.text, source)
                }
                if !entries.isEmpty {
                    let p95 = Int(ceil(0.95 * Double(entries.count))) - 1
                    print("Table \(size) KiB \(rows) rows entry p95 \(entries.sorted()[p95]) ms · changed exit p95 \(exits.sorted()[p95]) ms"
                        + " · cached exit p95 \(cachedExits.sorted()[p95]) ms (\(entries.count) transitions, \(columns) columns)")
                }
                times.sort()
                print("Editor \(size) KiB \(mode) p50 \(times[60]) ms p95 \(times[113]) ms (\(times.count) samples)"
                    + " · edit p95 \(edits.sorted()[113]) ms · layout p95 \(layouts.sorted()[113]) ms")
            }
        }
        store.sourceEditor.returnToReader()
        _ = await store.sourceEditor.flushPendingDraft()
    }

    /// Restoring a grid above the caret also requires stabilizing the viewport.
    /// Exclude the seek, the edit and positioning the destination from the timing.
    private func measureExitBelowTable(table: NSString, rows: Int, view: MarkdownSourceTextView, display: () -> Void) throws {
        let preview = try XCTUnwrap(view.livePreview)
        let value = rows == 4 ? "0400" : "0800"
        let lastValue = table.range(of: value + " |", options: .backwards)
        guard lastValue.location != NSNotFound else { return XCTFail("Missing last ISO value") }
        let cell = NSRange(location: lastValue.location, length: 0)
        let outside = NSRange(location: table.length + 1, length: 0)
        var times: [Double] = []
        for step in 0..<40 {
            try autoreleasepool {
                view.setSelectedRange(cell)
                view.scrollRangeToVisible(cell)
                display()
                let replacement = step == 39 ? value : String(6000 + step)
                let edited = NSRange(location: cell.location, length: 4)
                view.insertText(replacement, replacementRange: edited)
                XCTAssertEqual(view.textStorage?.mutableString.substring(with: edited), replacement)
                display()
                let destination = try XCTUnwrap(preview.glyphRect(at: outside.location))
                view.scroll(NSPoint(x: 0, y: max(0, destination.midY - view.visibleRect.height / 2)))
                display()
                let before = try XCTUnwrap(preview.glyphRect(at: outside.location))
                XCTAssertTrue(view.visibleRect.intersects(before))
                XCTAssertTrue(view.visibleRect.intersects(try XCTUnwrap(preview.glyphRect(at: cell.location))))
                let start = CACurrentMediaTime()
                view.setSelectedRange(outside)
                display()
                times.append((CACurrentMediaTime() - start) * 1000)
                let after = try XCTUnwrap(preview.glyphRect(at: outside.location))
                XCTAssertTrue(view.visibleRect.intersects(after))
                if step == 39 {
                    // Measuring an offscreen header lays it out, so check only after the last sample.
                    let header = try XCTUnwrap(preview.glyphRect(at: table.range(of: "| Lens").location))
                    XCTAssertGreaterThan(header.height, 100, "The table didn’t return to a grid.")
                }
            }
        }
        print("Below \(rows) rows changed exit p95 \(times.sorted()[37]) ms (\(times.count) transitions)")
    }

    /// Exercise scrolling over the grid, excluding the prose below short tables.
    private func measureTableScroll(rows: Int, sourceEnd: Int, view: NSTextView, display: () -> Void) throws {
        let scroll = try XCTUnwrap(view.enclosingScrollView)
        let clip = scroll.contentView
        let storage = try XCTUnwrap(view.textContentStorage)
        let manager = try XCTUnwrap(view.textLayoutManager)
        let distance: CGFloat = 240
        let steps = min(20, Int((CGFloat(rows) * 30 - view.visibleRect.height) / distance))
        guard steps > 0 else { return }
        var samples: [Double] = []
        for index in 0..<40 {
            try autoreleasepool {
                let before = clip.bounds.minY
                let direction: CGFloat = (index / steps).isMultiple(of: 2) ? 1 : -1
                let start = CACurrentMediaTime()
                clip.scroll(to: NSPoint(x: 0, y: max(0, before + direction * distance)))
                scroll.reflectScrolledClipView(clip)
                display()
                samples.append((CACurrentMediaTime() - start) * 1000)
                XCTAssertGreaterThan(abs(clip.bounds.minY - before), 1)
                let visible = try XCTUnwrap(manager.textViewportLayoutController.viewportRange)
                XCTAssertLessThan(storage.offset(from: storage.documentRange.location, to: visible.location), sourceEnd)
            }
        }
        view.scroll(.zero)
        display()
        print("Scroll \(rows) rows p95 \(samples.sorted()[37]) ms (\(samples.count) samples)")
    }

    private func withLiveWorkspace(
        _ source: String,
        vault: Bool = false,
        check: @MainActor (AppStore, MarkdownSourceTextView, NSPanel, URL) async throws -> Void
    ) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let url = try writeUTF8(source, to: "note.md", in: root)
        if vault { try writeUTF8("{}", to: ".obsidian/app.json", in: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()).environment(AppSceneCoordinator()))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = host
        defer {
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panel.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        panel.orderBack(nil)
        let view = try await openInLive(id, in: store, host: host)
        try await check(store, view, panel, url)
        store.sourceEditor.selectMode(.read)
        _ = await store.sourceEditor.flushPendingDraft()
    }

    private func openInLive(
        _ id: DocumentID, in store: AppStore, host: NSView, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> MarkdownSourceTextView {
        store.openDocument(id)
        await flushDocumentWork(store)
        let ready = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return store.sourceEditor.mode == .live && sourceView(host)?.livePreview != nil
        }
        XCTAssertTrue(ready, file: file, line: line)
        return try XCTUnwrap(sourceView(host), file: file, line: line)
    }

    private func settled(_ panel: NSPanel, _ condition: @MainActor () -> Bool) async -> Bool {
        await waitUntil {
            panel.contentView?.layoutSubtreeIfNeeded()
            return condition()
        }
    }

    private func isVisible(_ offset: Int, in view: MarkdownSourceTextView) -> Bool {
        guard let manager = view.textLayoutManager, let content = manager.textContentManager,
              let location = content.location(content.documentRange.location, offsetBy: offset) else { return false }
        manager.textViewportLayoutController.layoutViewport()
        guard let fragment = manager.textLayoutFragment(for: location) else { return false }
        let frame = fragment.layoutFragmentFrame.offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        return frame.height > 0 && view.visibleRect.intersects(frame)
    }

    private func topParagraph(_ view: MarkdownSourceTextView) -> String? {
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        guard let position = MarkdownViewport.capture(in: view) else { return nil }
        let text = view.string as NSString
        var offset = position.offset
        while offset < text.length, text.character(at: offset) == 10 { offset += 1 }
        let line = text.paragraphRange(for: NSRange(location: offset, length: 0))
        return text.substring(with: line)
    }

    private func scrollToParagraph(_ label: String, in view: MarkdownSourceTextView) async throws {
        let location = (view.string as NSString).range(of: label).location
        XCTAssertNotEqual(location, NSNotFound)
        // Resolve offscreen height estimates before the assertion. A first
        // scroll into an unlaid out table can move again on the next pass.
        let manager = try XCTUnwrap(view.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        var stable = 0
        let positioned = await waitUntil {
            if topParagraph(view)?.hasPrefix(label) == true {
                stable += 1
                return stable >= 4
            }
            stable = 0
            view.scrollRangeToVisible(NSRange(location: location, length: 0))
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            guard let frame = view.livePreview?.glyphRect(at: location) else { return false }
            view.scroll(NSPoint(x: 0, y: frame.minY - 12))
            return false
        }
        XCTAssertTrue(positioned)
    }

    func testCleanReloadMapsSelectionsAcrossSharedPrefixesAndComposedCharacters() {
        let old = "Line 1\nLine 3 🌊\nLine 4"
        let new = "Line 1\nLine 2 🐚\nLine 3 🌊\nLine 4"
        let selected = EditorSelection((old as NSString).range(of: "Line 3 🌊"))
        let change = EditorSourceChange(from: old, to: new)
        XCTAssertEqual(change.remap(selected).nsRange, (new as NSString).range(of: "Line 3 🌊"))
        let caret = EditorSelection(location: selected.endLocation)
        XCTAssertEqual(change.remap(caret).location, NSMaxRange((new as NSString).range(of: "Line 3 🌊")))
        XCTAssertEqual(EditorSourceChange(from: old, to: "").remap(selected), EditorSelection())
    }

    func testLiveFoldAttachmentPasteAcrossSelectionStopsBeforeCopy() async throws {
        let source = "# One\nprotected\n# Two\nvisible"
        try await withLiveWorkspace(source) { store, view, panel, url in
            guard await settled(panel, { view.folding?.buttons.count == 2 }) else { return XCTFail("No Live controls") }
            let region = try XCTUnwrap(store.folds.model?.regions.first)
            let undo = try XCTUnwrap(view.undoManager)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let root = url.deletingLastPathComponent()
            let file = root.deletingLastPathComponent().appendingPathComponent("Gear.stl")
            let bytes = Data("solid Gear\nendsolid Gear".utf8)
            try bytes.write(to: file)
            XCTAssertTrue(board.setString(file.absoluteString, forType: .fileURL))
            XCTAssertTrue(EditorAttachmentController.accepts(board))
            XCTAssertNotNil(view.attachments)
            var requested = false
            view.attachments = EditorAttachmentController(message: { text, _ in XCTFail(text) }) {
                requested = true
                return nil
            }
            view.folding?.toggle(region.id)
            let all = NSRange(location: 0, length: source.utf16.count)
            view.setSelectedRange(all)
            XCTAssertEqual(view.foldFilter?.hidden, [region.body.utf16])
            XCTAssertFalse(view.accessibilityValue()?.contains("protected") == true)
            XCTAssertFalse(undo.canUndo)
            view.paste(from: board)
            XCTAssertFalse(requested)
            XCTAssertEqual(view.selectedRange(), all)
            XCTAssertEqual(view.string, source)
            XCTAssertEqual(store.sourceEditor.text, source)
            XCTAssertEqual(view.accessibilityValue(), source)
            XCTAssertFalse(undo.canUndo)
            XCTAssertFalse(store.sourceEditor.session.hasUnsavedChanges)
            XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("attachments").path))
            let revealed = await waitUntil { store.folds.closed.isEmpty }
            XCTAssertTrue(revealed)
        }
    }

    func testLiveFoldAttachmentClosingDuringCopy() async throws {
        let source = "# One\nbefore\nprotected\nafter\n# Two\nvisible"
        for replacing in [false, true] {
            try await withLiveWorkspace(source) { store, view, panel, url in
                guard await settled(panel, { view.folding?.buttons.count == 2 }) else { return XCTFail("No Live controls") }
                let region = try XCTUnwrap(store.folds.model?.regions.first)
                let undo = try XCTUnwrap(view.undoManager)
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                let root = url.deletingLastPathComponent()
                let file = root.deletingLastPathComponent().appendingPathComponent("Gear.stl")
                let bytes = Data("solid Gear\nendsolid Gear".utf8)
                try bytes.write(to: file)
                XCTAssertTrue(board.setString(file.absoluteString, forType: .fileURL))
                let id = try XCTUnwrap(store.currentDocumentID)
                let library = try XCTUnwrap(store.library(for: id.libraryID))
                let writer = AttachmentWriter(context: WikiLibrary(library: library, source: id), stateURL: store.persistence.fileURL)
                let barrier = ScanBarrier()
                barrier.arm()
                defer { barrier.releasePausedScan() }
                var warning: String?
                view.attachments = EditorAttachmentController(message: { text, failed in
                    if failed { warning = text }
                }) {
                    .init(copy: { inputs in
                        barrier.onBeforeOpenRoot()
                        return try writer.insert(inputs)
                    }, current: { true })
                }
                var range = (source as NSString).range(of: "protected")
                if !replacing { range.length = 0 }
                view.setSelectedRange(range)
                view.paste(from: board)
                guard await waitUntil(condition: { barrier.scansSinceArm == 1 }) else { return XCTFail("Copy did not start") }
                view.folding?.toggle(region.id)
                XCTAssertEqual(view.foldFilter?.hidden, [region.body.utf16])
                XCTAssertTrue(region.body.utf16.contains(range.location))
                XCTAssertFalse(view.accessibilityValue()?.contains("protected") == true)
                let parked = NSRange(location: region.body.utf16.lowerBound - 1, length: 0)
                XCTAssertEqual(view.selectedRange(), parked)
                XCTAssertFalse(undo.canUndo)
                barrier.releasePausedScan()
                guard await waitUntil(condition: { warning != nil || view.string != source }) else { return XCTFail("Copy did not finish") }
                let link = "[Gear.stl](attachments/Gear.stl)"
                let expected = replacing ? source : source.replacingOccurrences(of: "protected", with: link + "protected")
                XCTAssertEqual(view.string, expected)
                XCTAssertEqual(store.sourceEditor.text, expected)
                XCTAssertEqual(view.accessibilityValue(), expected)
                XCTAssertEqual(view.selectedRange(), replacing ? parked : NSRange(location: range.location + link.utf16.count, length: 0))
                XCTAssertEqual(undo.canUndo, !replacing)
                XCTAssertEqual(warning, replacing ? "The note changed before we could insert the links. We copied one file to “attachments” in the original library (Gear.stl)." : nil)
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("attachments/Gear.stl")), bytes)
                let revealed = await waitUntil { store.folds.closed.isEmpty }
                XCTAssertTrue(revealed)
                XCTAssertEqual(store.sourceEditor.session.hasUnsavedChanges, !replacing)
                if !replacing { _ = await store.sourceEditor.session.save() }
                XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
            }
        }
    }

    func testLiveFoldAttachmentAndCompletionUndoRedo() async throws {
        for paste in [true, false] {
            let token = paste ? "" : "[[#Z"
            let source = "# One\nbefore\ninsert " + token + "\nprotected\n# Zebra\nend"
            let link = paste ? "[Gear.stl](attachments/Gear.stl)" : "[[#Zebra]]"
            let result = source.replacingOccurrences(of: "insert " + token, with: "insert " + link)
            try await withLiveWorkspace(source) { store, view, panel, url in
                guard await settled(panel, { view.folding?.buttons.count == 2 }) else { return XCTFail("No Live controls") }
                let undo = try XCTUnwrap(view.undoManager)
                let caret = NSMaxRange((source as NSString).range(of: "insert " + token))
                view.setSelectedRange(NSRange(location: caret, length: 0))
                XCTAssertFalse(undo.canUndo)
                if paste {
                    let file = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Gear.stl")
                    let bytes = Data("solid Gear\nendsolid Gear".utf8)
                    try bytes.write(to: file)
                    let board = NSPasteboard.withUniqueName()
                    defer { board.releaseGlobally() }
                    XCTAssertTrue(board.setString(file.absoluteString, forType: .fileURL))
                    XCTAssertNotNil(view.attachments)
                    view.paste(from: board)
                    guard await waitUntil(condition: { view.string != source }) else { return XCTFail("No attachment") }
                    XCTAssertEqual(try Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("attachments/Gear.stl")), bytes)
                } else {
                    panel.orderOut(nil)
                    panel.setFrameOrigin(NSScreen.main?.visibleFrame.origin ?? .zero)
                    XCTAssertTrue(panel.makeFirstResponder(view))
                    let controller = try XCTUnwrap(view.completion)
                    controller.changed(view.string)
                    await controller.request?.value
                    XCTAssertNotNil(controller.panel)
                    XCTAssertTrue(controller.handle(#selector(NSResponder.insertTab(_:))))
                    XCTAssertNil(controller.panel)
                }
                XCTAssertEqual(view.string, result)
                XCTAssertTrue(undo.canUndo)
                for redo in [false, true] {
                    let before = redo ? source : result
                    let after = redo ? result : source
                    _ = await store.sourceEditor.session.save()
                    XCTAssertEqual(try Data(contentsOf: url), Data(before.utf8))
                    guard await waitUntil(condition: {
                        panel.contentView?.layoutSubtreeIfNeeded()
                        // The count returns only after Live rebuilds its ranges from the new parse.
                        return store.folds.model != nil && store.folds.liveCount == 0 && view.folding?.buttons.count == 2
                    }) else { return XCTFail("Missing control after edit") }
                    let region = try XCTUnwrap(store.folds.model?.regions.first)
                    view.folding?.toggle(region.id)
                    XCTAssertEqual(view.string, before)
                    XCTAssertEqual(view.foldFilter?.hidden, [region.body.utf16])
                    XCTAssertTrue(region.body.utf16.contains(caret))
                    XCTAssertFalse(view.accessibilityValue()?.contains("insert") == true)
                    if redo { XCTAssertTrue(undo.canRedo); undo.redo() }
                    else { undo.undo() }
                    XCTAssertEqual(view.string, after)
                    XCTAssertEqual(view.accessibilityValue(), after)
                    XCTAssertEqual(store.sourceEditor.text, after)
                    let revealed = await waitUntil { store.folds.closed.isEmpty }
                    XCTAssertTrue(revealed)
                }
                _ = await store.sourceEditor.session.save()
                XCTAssertEqual(try Data(contentsOf: url), Data(result.utf8))
            }
        }
    }

    func testLiveFoldCompletionOnHeadingAboveClosedBody() async throws {
        let body = "\nprotected 🌊\nsecond line\n"
        let source = "# See [[#Z" + body + "# Zebra\nend"
        let expected = "# See [[#Zebra]]" + body + "# Zebra\nend"
        try await withLiveWorkspace(source) { store, view, panel, url in
            guard await settled(panel, { view.folding?.buttons.count == 2 }) else { return XCTFail("No Live controls") }
            panel.orderOut(nil)
            panel.setFrameOrigin(NSScreen.main?.visibleFrame.origin ?? .zero)
            XCTAssertTrue(panel.makeFirstResponder(view))
            let controller = try XCTUnwrap(view.completion)
            let undo = try XCTUnwrap(view.undoManager)
            let region = try XCTUnwrap(store.folds.model?.regions.first)
            view.setSelectedRange(NSRange(location: region.body.utf16.lowerBound - 1, length: 0))
            view.folding?.toggle(region.id)
            controller.changed(view.string)
            await controller.request?.value
            XCTAssertNotNil(controller.panel)
            XCTAssertEqual(view.foldFilter?.hidden, [region.body.utf16])
            XCTAssertEqual(view.selectedRange().location, region.body.utf16.lowerBound - 1)
            XCTAssertFalse(view.accessibilityValue()?.contains("protected") == true)
            XCTAssertTrue(controller.handle(#selector(NSResponder.insertTab(_:))))
            XCTAssertNil(controller.panel)
            XCTAssertEqual(view.string, expected)
            XCTAssertEqual(store.sourceEditor.text, expected)
            let shifted = try XCTUnwrap(view.foldFilter?.hidden.first)
            XCTAssertEqual((view.string as NSString).substring(with: NSRange(shifted)), String(body.dropFirst()))
            XCTAssertEqual(store.folds.closed, [region.id])
            XCTAssertEqual(view.accessibilityValue(), "# See [[#Zebra]]\n# Zebra\nend")
            XCTAssertTrue(undo.canUndo)
            undo.undo()
            XCTAssertEqual(view.string, source)
            XCTAssertEqual(store.sourceEditor.text, source)
            XCTAssertEqual(view.foldFilter?.hidden, [region.body.utf16])
            XCTAssertEqual(store.folds.closed, [region.id])
            XCTAssertEqual(view.accessibilityValue(), "# See [[#Z\n# Zebra\nend")
            XCTAssertFalse(undo.canUndo)
            undo.redo()
            XCTAssertEqual(view.string, expected)
            _ = await store.sourceEditor.session.save()
            XCTAssertEqual(try Data(contentsOf: url), Data(expected.utf8))
        }
    }

    func testLiveFoldCommandsFollowModeModelResearchAndLimit() async throws {
        let source = "# One\nhidden\n# Two\nvisible"
        try await withLiveWorkspace(source) { store, view, panel, _ in
            let editor = store.sourceEditor
            @MainActor func menu() -> FoldMenu { FoldMenu(store: store, front: nil) }
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return menu().all && menu().current
            }) else { return XCTFail("Live commands unavailable") }
            XCTAssertFalse(menu().unfold)
            menu().perform(.all)
            XCTAssertTrue(menu().unfold)
            XCTAssertFalse(menu().all)
            editor.selectMode(.source)
            XCTAssertFalse(menu().all || menu().current || menu().unfold)
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.folding == nil && !store.folds.hasLiveFolds
            }) else { return XCTFail("Source retained Live folds") }
            editor.selectMode(.live)
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return menu().unfold
            }) else { return XCTFail("Live commands not restored") }
            menu().perform(.none)
            view.setSelectedRange((source as NSString).range(of: "visible"))
            store.researchSelection()
            XCTAssertNotNil(store.passageResearch)
            XCTAssertFalse(menu().all || menu().current || menu().unfold)
            store.closeResearch()
            XCTAssertTrue(menu().all)
            editor.text = "plain"
            XCTAssertNil(store.folds.model)
            XCTAssertFalse(menu().all || menu().current || menu().unfold)
            await store.folds.pending?.value
            XCTAssertFalse(menu().all || menu().current || menu().unfold)
        }
        let long = "# Long\n" + String(repeating: "x\n", count: LiveFoldFilter.limit + 1)
        try await withLiveWorkspace(long) { store, _, panel, _ in
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return FoldMenu(store: store, front: nil).all
            }) else { return XCTFail("Fold All must explain the limit") }
            FoldMenu(store: store, front: nil).perform(.all)
            XCTAssertFalse(store.folds.hasLiveFolds)
        }
    }

    func testLiveFoldMarkedSelectionAndExplicitReplacement() async throws {
        let source = "# One\nhidden\n# Two\nvisible"
        for explicit in [false, true] {
            try await withLiveWorkspace(source) { store, view, panel, url in
                guard await settled(panel, { view.folding?.buttons.count == 2 }) else { return XCTFail("Missing Live controls") }
                panel.makeFirstResponder(view)
                let first = try XCTUnwrap(store.folds.model?.regions.first)
                view.folding?.toggle(first.id)
                let all = NSRange(location: 0, length: source.utf16.count)
                let implicit = NSRange(location: NSNotFound, length: 0)
                if !explicit { view.setSelectedRange(all) }
                XCTAssertEqual(view.foldFilter?.hidden, [first.body.utf16])
                let range = explicit ? all : implicit
                let caret = NSRange(location: 1, length: 0)
                let unmarked = view.markedRange()
                view.setMarkedText("´", selectedRange: caret, replacementRange: range)
                XCTAssertEqual(view.string, source)
                XCTAssertEqual(store.sourceEditor.text, source)
                XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
                XCTAssertFalse(view.hasMarkedText())
                XCTAssertEqual(view.markedRange(), unmarked)
                XCTAssertEqual(view.markedRange().length, 0)
                XCTAssertFalse(view.undoManager?.canUndo == true)
                XCTAssertFalse(store.sourceEditor.session.hasUnsavedChanges)
                guard view.string == source, !view.hasMarkedText() else { return }
                guard await waitUntil(condition: { store.folds.closed.isEmpty }) else { return XCTFail("Still folded") }
                view.setMarkedText("か", selectedRange: caret, replacementRange: range)
                XCTAssertTrue(view.hasMarkedText())
                XCTAssertEqual(view.string, "か")
                view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: implicit)
                XCTAssertEqual(view.string, "かな")
                view.setMarkedText("仮名", selectedRange: caret, replacementRange: view.markedRange())
                view.unmarkText()
                XCTAssertEqual(view.string, "仮名")
            }
        }
    }

    /// Unfolding must outlast one display pass before a jump. Shorter pauses
    /// leave the previous layout in place and do not reproduce the stuck scroll.
    private func settle(_ view: MarkdownSourceTextView, in panel: NSPanel) async throws {
        for _ in 0..<15 {
            panel.contentView?.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func expectVisible(_ offset: Int, _ step: String, _ view: MarkdownSourceTextView, in panel: NSPanel, line: UInt = #line) async throws {
        var frame = CGRect.null
        let reached = await waitUntil {
            panel.contentView?.layoutSubtreeIfNeeded()
            guard view.selectedRange().location == offset,
                  let layout = view.textLayoutManager, let content = view.textContentStorage, let length = view.textStorage?.length,
                  let location = content.location(content.documentRange.location, offsetBy: min(offset, length - 1)) else { return false }
            layout.textViewportLayoutController.layoutViewport()
            frame = layout.textLayoutFragment(for: location)?.layoutFragmentFrame ?? .null
            guard frame.height > 0 else { return false }
            return view.visibleRect.contains(NSPoint(x: view.visibleRect.midX, y: frame.midY + view.textContainerOrigin.y))
        }
        XCTAssertTrue(reached, "\(step): line at \(frame), view at \(view.visibleRect), selection \(view.selectedRange())", line: line)
    }

    func testOutlineJumpsScrollAfterLiveFolds() async throws {
        let lines = { (name: String) in (1...40).map { "\(name) \($0)" }.joined(separator: "\n\n") }
        let source = "# Trip\n\n## Line\n\n" + lines("Break") + "\n\n## Plan\n\n" + lines("First") + "\n\n# Other\n\nend"
        let offset = { (heading: String) in (source as NSString).range(of: heading).location }
        try await withLiveWorkspace(source) { store, view, panel, url in
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return store.folds.liveCount == 0 && view.folding?.buttons.isEmpty == false
            }) else { return XCTFail("No Live controls") }
            let regions = try XCTUnwrap(store.folds.model?.regions)
            let outline = try XCTUnwrap(store.loadedDocument?.outline)
            XCTAssertEqual(outline.map(\.title), ["Trip", "Line", "Plan", "Other"])
            let folding = try XCTUnwrap(view.folding)
            try await settle(view, in: panel)

            folding.toggle(regions[0].id)
            try await settle(view, in: panel)
            folding.performFold(.none)
            try await settle(view, in: panel)
            store.jumpToHeading(outline[2])
            try await expectVisible(offset("## Plan"), "outline after unfolding", view, in: panel)
            XCTAssertNil(view.foldFilter)

            // Jump repeatedly without letting layout settle between actions.
            // End away from the current heading, or ignoring every jump would pass.
            store.followHeading("Plan")
            store.followHeading("Line")
            store.followHeading("Other")
            try await expectVisible(offset("# Other"), "consecutive links", view, in: panel)
            try await settle(view, in: panel)
            try await expectVisible(offset("# Other"), "consecutive links after layout", view, in: panel)
            folding.toggle(regions[0].id)
            folding.performFold(.none)
            folding.toggle(regions[1].id)
            folding.toggle(regions[3].id)
            let closed = [regions[1].body.utf16, regions[3].body.utf16]
            XCTAssertEqual(view.foldFilter?.hidden, closed)
            store.jumpToHeading(outline[2])
            try await expectVisible(offset("## Plan"), "outline straight after folding twice", view, in: panel)
            XCTAssertEqual(view.foldFilter?.hidden, closed, "A jump to a visible heading must keep other folds")
            store.followHeading("Trip")
            store.jumpToHeading(outline[3])
            try await expectVisible(offset("# Other"), "outline straight after a link", view, in: panel)
            XCTAssertEqual(view.foldFilter?.hidden, closed)

            // Reopening a later section leaves the layout above it in place.
            // A nil target is the end of the note, past the last line.
            for (region, start, target) in [(1, 0, 3), (2, 0, 3), (2, 1, 3), (1, 3, 2), (2, 0, nil)] as [(Int, Int, Int?)] {
                folding.performFold(.none)
                store.jumpToHeading(outline[start])
                try await settle(view, in: panel)
                folding.toggle(regions[region].id)
                XCTAssertEqual(view.foldFilter?.hidden, [regions[region].body.utf16])
                try await settle(view, in: panel)
                folding.toggle(regions[region].id)
                XCTAssertNil(view.foldFilter)
                try await settle(view, in: panel)
                let step = "reopening section \(region) from \(start)"
                if let target {
                    store.jumpToHeading(outline[target])
                    try await expectVisible(offset(target == 3 ? "# Other" : "## Plan"), step, view, in: panel)
                } else {
                    let end = NSRange(location: (source as NSString).length, length: 0)
                    view.setSelectedRange(end)
                    view.scrollRangeToVisible(end)
                    try await expectVisible(end.location, step, view, in: panel)
                }
            }

            XCTAssertEqual(view.string, source)
            XCTAssertEqual(store.sourceEditor.text, source)
            XCTAssertFalse(store.sourceEditor.session.hasUnsavedChanges)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), source)
        }
    }

    /// Follow suggestions and Outline rows into a closed section of a vault
    /// note. Hidden comments and breaks shift both titles and offsets.
    func testHeadingJumpsRevealFoldedVaultSections() async throws {
        func filler(_ name: String) -> String { (1...40).map { "\(name) \($0)" }.joined(separator: "\n\n") }
        let source = """
        # Trip %% private 🦊 %%

        ## Line 1<br>Line 2

        \(filler("Break"))

        %%
        ## Plan

        Secret
        %%

        ## Plan

        \(filler("First"))

        ## Plan %% draft %%

        \(filler("Second"))

        # Other

        \(filler("Other"))
        """
        try await withLiveWorkspace(source, vault: true) { store, view, panel, url in
            defer { store.shutdownMonitoring() }
            guard await settled(panel, { view.folding?.buttons.isEmpty == false && store.folds.model != nil }) else { return XCTFail("No Live controls") }
            let regions = try XCTUnwrap(store.folds.model?.regions)
            XCTAssertEqual(regions.map(\.kind), [1, 2, 2, 2, 1].map { .heading(level: $0) })
            let trip = regions[0].id, other = regions[4].id
            let outline = try XCTUnwrap(store.loadedDocument?.outline)
            XCTAssertEqual(outline.map(\.title), ["Trip", "Line 1 Line 2", "Plan", "Plan", "Other"])

            let id = try XCTUnwrap(store.currentDocumentID)
            let provider = EditorCompletionProvider(store.completionSource(for: id))
            func target(_ name: String, _ index: Int) async throws -> String {
                let text = source + "\n\n[[#" + name
                let token = try XCTUnwrap(MarkdownCompletion.token(in: text as NSString, caret: text.utf16.count))
                let rows = await provider.results(token, text: text)
                XCTAssertEqual(rows.count, name == "Plan" ? 2 : 1, "\(rows)")
                return try XCTUnwrap(rows.indices.contains(index) ? rows[index].target : nil)
            }
            let first = (source as NSString).range(of: "## Plan\n\nFirst").location
            let jumps = try await [
                (target("Line", 0), outline[1], (source as NSString).range(of: "## Line 1").location),
                (target("Plan", 0), outline[2], first),
                (target("Plan", 1), outline[3], (source as NSString).range(of: "## Plan %%").location)
            ]
            for (link, heading, offset) in jumps {
                for outlineJump in [false, true] {
                    let label = "Live \(heading.id), Outline \(outlineJump)"
                    view.folding?.performFold(.none)
                    view.setSelectedRange(NSRange())
                    view.folding?.toggle(trip)
                    view.folding?.toggle(other)
                    XCTAssertEqual(store.folds.closed, [trip, other], label)
                    XCTAssertTrue(view.foldFilter?.hidden.contains { $0.contains(offset) } == true, label)
                    if outlineJump { store.jumpToHeading(heading) } else { store.followHeading(link) }
                    let reached = await settled(panel) { store.folds.closed == [other] && view.selectedRange() == NSRange(location: offset, length: 0) && isVisible(offset, in: view) }
                    XCTAssertTrue(reached, "\(label): \(view.selectedRange()), \(store.folds.closed.count) closed")
                    XCTAssertEqual(view.foldFilter?.hidden, [regions[4].body.utf16], label)
                    XCTAssertNil(store.banners.statusBanner, label)
                }
            }
            XCTAssertEqual(view.string, source)
            XCTAssertFalse(store.sourceEditor.session.hasUnsavedChanges)

            store.sourceEditor.selectMode(.read)
            guard await settled(panel, {
                !store.sourceEditor.isEditing && store.folds.reader?.textView != nil && store.folds.model != nil && !store.folds.isUsingEditor
            }) else { return XCTFail("Read didn't open") }
            let rendered = try XCTUnwrap(store.renderedDocument)
            for (link, heading, _) in jumps {
                let place = try XCTUnwrap(rendered.headings.first { $0.id == heading.id }).range.location
                for outlineJump in [false, true] {
                    let label = "Read \(heading.id), Outline \(outlineJump)"
                    let reader = try XCTUnwrap(store.folds.reader)
                    let text = try XCTUnwrap(reader.textView)
                    reader.performFold(.none)
                    store.activeHeadingID = nil
                    store.folds.close([trip, other])
                    let folded = await settled(panel) { !text.string.contains("Line 1") && !text.string.contains("Other 1") }
                    XCTAssertTrue(folded, label)
                    if outlineJump { store.jumpToHeading(heading) } else { store.followHeading(link) }
                    let reached = await settled(panel) {
                        guard store.folds.closed == [other], let y = reader.lineY(place) else { return false }
                        // The view can't scroll past either end.
                        let end = max(0, text.frame.height - text.visibleRect.height)
                        return abs(text.visibleRect.minY - min(max(0, y - 16), end)) < 2
                    }
                    XCTAssertTrue(reached, "\(label): line \(String(describing: reader.lineY(place))), view \(text.visibleRect)")
                    XCTAssertEqual(store.activeHeadingID, heading.id, label)
                    XCTAssertTrue(text.string.contains("First 1"), label)
                    XCTAssertFalse(text.string.contains("Other 1") || text.string.contains("Secret"), label)
                    XCTAssertNil(store.banners.statusBanner, label)
                }
            }
            XCTAssertEqual(try Data(contentsOf: url), Data(source.utf8))
        }
    }

    func testTagRenameInLiveKeepsUntouchedFoldAndText() async throws {
        let original = """
        # Trip

        #travel %% ask about #travel/japan %%

        # Packing

        Passport 🧳 and `#travel`

        # Notes

        #travel again

        # Food

        Noodles
        """
        let renamed = """
        # Trip

        #holidays %% ask about #holidays/japan %%

        # Packing

        Passport 🧳 and `#travel`

        # Notes

        #holidays again

        # Food

        Noodles
        """
        try await withLiveWorkspace(original, vault: true) { store, view, panel, url in
            defer { store.shutdownMonitoring() }
            let id = try XCTUnwrap(store.currentDocumentID)
            let library = try XCTUnwrap(store.library(for: id.libraryID))
            let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
            await flushDocumentWork(store)
            guard await settled(panel, { view.folding?.buttons.count == 4 && store.folds.model != nil }) else { return XCTFail("No Live controls") }
            let regions = try XCTUnwrap(store.folds.model?.regions)
            // Close two untouched sections, on either side of one that changes.
            for index in [1, 2, 3] { view.folding?.toggle(regions[index].id) }
            XCTAssertEqual(store.folds.closed, Set(regions[1...3].map(\.id)))
            let kept = Set([regions[1].id, regions[3].id])

            let rename = try XCTUnwrap(TagRename(from: "travel", to: "holidays"))
            let plan = try await store.previewTagRename(rename, in: library)
            XCTAssertEqual(plan.rows.map(\.count), [3])
            XCTAssertEqual(plan.rows.map(\.hiddenCount), [1])
            let result = try await store.applyTagRename(plan)
            XCTAssertTrue(result.remaining.isEmpty)
            await flushDocumentWork(store)
            let bodies = [("\nPassport", "# Notes"), ("\nNoodles", nil)].map { start, end in
                let text = renamed as NSString
                return text.range(of: start).location..<(end.map { text.range(of: $0).location } ?? text.length)
            }
            let restored = await settled(panel) { view.string == renamed && store.folds.model != nil && store.folds.liveCount == bodies.count && view.foldFilter?.hidden == bodies }
            XCTAssertTrue(restored, "\(view.string), \(String(describing: view.foldFilter?.hidden))")
            XCTAssertEqual(store.folds.closed, kept)
            XCTAssertEqual(store.closedFolds(for: id).intersection(kept), kept)
            XCTAssertEqual(store.sourceEditor.text, renamed)
            XCTAssertEqual(try Data(contentsOf: url), Data(renamed.utf8))
            XCTAssertFalse(store.sourceEditor.session.hasActiveConflict || store.sourceEditor.session.hasUnsavedChanges)

            // The next edit and save start from the renamed text, folds included.
            let offset = (renamed as NSString).range(of: "again").upperBound
            view.insertText("!", replacementRange: NSRange(location: offset, length: 0))
            _ = await store.sourceEditor.session.save()
            let edited = renamed.replacingOccurrences(of: "again", with: "again!")
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), edited)
            XCTAssertEqual(view.string, edited)
            let shifted = [bodies[0], bodies[1].lowerBound + 1..<bodies[1].upperBound + 1]
            let stillClosed = await settled(panel) { store.folds.model != nil && store.folds.liveCount == shifted.count && view.foldFilter?.hidden == shifted }
            XCTAssertTrue(stillClosed, String(describing: view.foldFilter?.hidden))
            view.folding?.performFold(.none)
            XCTAssertNil(view.foldFilter)
            XCTAssertEqual(view.accessibilityValue(), edited)
        }
    }

    func testLiveFoldReloadPreservesUnchangedSectionAndSavesExternalText() async throws {
        let original = "# One\nhidden\n# Two\nold\n# Three\nlast"
        try await withLiveWorkspace(original) { store, view, panel, url in
            guard await settled(panel, { view.folding?.buttons.count == 3 }) else { return XCTFail("No Live buttons") }
            let id = try XCTUnwrap(store.currentDocumentID)
            let regions = try XCTUnwrap(store.folds.model?.regions)
            view.folding?.toggle(regions[0].id)
            view.folding?.toggle(regions[1].id)
            let revised = original.replacingOccurrences(of: "old", with: "outside")
            try Data(revised.utf8).write(to: url, options: .atomic)
            store.reloadCurrentDocumentPreservingAnchor(for: id)
            await flushDocumentWork(store)
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.string == revised && store.folds.model != nil && view.foldFilter?.hidden == [regions[0].body.utf16]
            }) else { return XCTFail("Wrong text or folds after reload: \(view.string), \(String(describing: view.foldFilter?.hidden))") }
            XCTAssertEqual(store.sourceEditor.text, revised)
            XCTAssertEqual(store.folds.closed, [regions[0].id])
            XCTAssertTrue(store.folds.wanted.contains(regions[0].id))
            view.insertText("!", replacementRange: NSRange(location: revised.utf16.count, length: 0))
            XCTAssertEqual(store.sourceEditor.text, revised + "!")
            _ = await store.sourceEditor.session.save()
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), revised + "!")
            XCTAssertEqual(view.string, store.sourceEditor.text)
        }
    }

    func testLiveFoldUseDiskAndDraftRecoveryRetainUnchangedSection() async throws {
        let original = "# One\nhidden\n# Two\nold"
        try await withLiveWorkspace(original) { store, view, panel, url in
            let editor = store.sourceEditor
            let session = editor.session
            session.startAutosaving(after: .seconds(60))
            guard await settled(panel, { view.folding?.buttons.count == 2 }) else { return XCTFail("No Live buttons") }
            let first = try XCTUnwrap(store.folds.model?.regions.first)
            view.folding?.toggle(first.id)
            view.insertText("!", replacementRange: NSRange(location: original.utf16.count, length: 0))
            let disk = original + " outside"
            try Data(disk.utf8).write(to: url, options: .atomic)
            _ = await session.refreshFromDisk()
            XCTAssertTrue(session.hasActiveConflict)
            let blocked = FoldMenu(store: store, front: nil)
            XCTAssertFalse(blocked.current || blocked.all || blocked.unfold)
            let used = await session.useDiskVersion()
            XCTAssertTrue(used)
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.string == disk && view.foldFilter?.hidden == [first.body.utf16]
            }) else { return XCTFail("Use Disk lost a fold") }
            let restored = FoldMenu(store: store, front: nil)
            XCTAssertTrue(restored.all && restored.unfold && restored.current)
            let id = try XCTUnwrap(store.currentDocumentID)
            editor.documentWillChange()
            _ = await editor.flushPendingDraft()
            guard await waitUntil(condition: { !editor.isEditing }) else { return XCTFail() }
            // Normal close flushes autosave. Seed the recovery copy a crash would leave.
            let draft = EditorDraft(documentID: id, baseRawData: Data(disk.utf8), editedText: disk + " draft", version: 100)
            _ = try await store.editorDraftStore.save(draft)
            editor.selectMode(.live)
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                return session.hasRecoverableDraft && editor.isEditing
            }) else { return XCTFail("No draft") }
            editor.paneActions.onRecoverDraft?()
            guard await waitUntil(condition: {
                panel.contentView?.layoutSubtreeIfNeeded()
                let current = editor.readingPosition.view
                return current?.string == disk + " draft" && current?.foldFilter?.hidden == [first.body.utf16]
            }) else { return XCTFail("Recovery lost a fold") }
        }
    }

    func testLiveExternalReloadKeepsViewportAndSelectedText() async throws {
        let body = (1...160).map { "Paragraph \($0) see [the guide](https://example.com/path/\($0)/guide) and **more**.\n\n" }.joined()
        let original = "# Trip\n\n" + body
        try await withLiveWorkspace(original) { store, view, panel, url in
            let label = "Paragraph 100 "
            panel.makeFirstResponder(view)
            view.setSelectedRange((view.string as NSString).range(of: "Paragraph 101 "))
            try await scrollToParagraph(label, in: view)
            XCTAssertTrue(topParagraph(view)?.hasPrefix(label) == true)
            let id = try XCTUnwrap(store.currentDocumentID)
            let revised = "# Trip\n\n" + String(repeating: "A new stop 🌊\n\n", count: 40) + body
            try Data(revised.utf8).write(to: url, options: .atomic)
            store.reloadCurrentDocumentPreservingAnchor(for: id)
            await flushDocumentWork(store)
            let loaded = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.string == revised && topParagraph(view)?.hasPrefix(label) == true
            }
            XCTAssertTrue(loaded, topParagraph(view) ?? "No viewport")
            XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "Paragraph 101 ")
            XCTAssertFalse(store.sourceEditor.session.hasUnsavedChanges)
        }
    }

    func testLiveImageAppearingAboveViewportKeepsTheReadingPosition() async throws {
        let body = (1...80).map { "Paragraph \($0) with **stars**\n\n" }.joined()
        let source = "# Night\n\n![Sky](sky.png)\n\n" + body
        try await withLiveWorkspace(source) { store, view, panel, url in
            let label = "Paragraph 9 "
            let imageOffset = (source as NSString).range(of: "![Sky]").location
            let preview = try XCTUnwrap(view.livePreview)
            try await scrollToParagraph(label, in: view)
            let missing = await waitUntil { !preview.isLoadingMedia }
            XCTAssertTrue(missing)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 300, pixelsHigh: 240, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ))
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: url.deletingLastPathComponent().appendingPathComponent("sky.png"), options: .atomic)
            var stable = 0
            let displayed = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                guard (preview.glyphRect(at: imageOffset)?.height ?? 0) > 200 else { return false }
                _ = self.topParagraph(view)
                stable += 1
                return stable >= 4
            }
            XCTAssertTrue(displayed)
            XCTAssertTrue(topParagraph(view)?.hasPrefix(label) == true, topParagraph(view) ?? "No viewport")
            XCTAssertFalse(store.sourceEditor.session.hasUnsavedChanges)
            XCTAssertEqual(view.string, source)
        }
    }

    func testWhatsNewReturnsToScrolledProseInEachMode() async throws {
        let body = (1...100).map { "Paragraph \($0) by the lagoon.\n\n" }.joined()
        try await withLiveWorkspace(body) { store, _, panel, _ in
            let host = try XCTUnwrap(panel.contentView)
            for mode in [MarkdownWorkspaceMode.live, .source, .read] {
                store.sourceEditor.selectMode(mode)
                let ready = await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return store.sourceEditor.mode == mode && (mode == .read
                        ? store.passageSelection.linkView != nil : sourceView(host).map { ($0.livePreview != nil) == (mode == .live) } == true)
                }
                XCTAssertTrue(ready)
                var label = "Paragraph 50 "
                if mode == .read {
                    let view = try XCTUnwrap(store.passageSelection.linkView)
                    try await Task.sleep(for: .milliseconds(250))
                    view.scroll(NSPoint(x: 0, y: 870))
                } else {
                    let view = try XCTUnwrap(sourceView(host))
                    if mode == .live {
                        try await scrollToParagraph(label, in: view)
                    } else {
                        view.scroll(NSPoint(x: 0, y: 1100))
                        label = try XCTUnwrap(topParagraph(view))
                        XCTAssertFalse(label.hasPrefix("Paragraph 1 "))
                    }
                }
                store.openWhatsNew()
                let saved = store.currentLiveAnchor
                let detached = await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return sourceView(host) == nil && store.sourceEditor.readingPosition.view == nil && store.passageSelection.activeSurface == nil
                }
                XCTAssertTrue(detached)
                await store.whatsNewRenderTask?.value
                store.closeWhatsNew()
                let restored = await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    if mode == .read {
                        return abs((store.passageSelection.linkView?.visibleRect.minY ?? 0) - 870) < 1
                    }
                    guard let view = sourceView(host) else { return false }
                    return topParagraph(view)?.hasPrefix(label) == true
                }
                XCTAssertTrue(restored, "Failed to restore \(mode)")
                XCTAssertEqual(store.sourceEditor.mode, mode)
                if mode == .read {
                    XCTAssertNotNil(saved.viewport)
                    XCTAssertEqual(saved, store.currentLiveAnchor)
                }
            }
        }
    }

    func testSourceAndLiveKeepTheScrolledParagraphAcrossModeChangesAndSave() async throws {
        let grid = "| Stop | ISO |\n| --- | --- |\n" + (1...40).map { "| Stop \($0) | 800 |\n" }.joined() + "\n"
        let body = (1...110).map { "Paragraph \($0) [link](https://example.com/path/\($0))\n\n" }.joined()
        try await withLiveWorkspace(grid + grid + grid + body) { store, view, panel, _ in
            let label = "Paragraph 50 "
            try await scrollToParagraph(label, in: view)
            let recorded = await waitUntil {
                store.currentLiveAnchor.coordinateSpace == .editor && store.currentLiveAnchor.snippet.hasPrefix(label)
            }
            XCTAssertTrue(recorded, "No end-of-gesture event is required.")
            let anchor = store.currentLiveAnchor
            store.reRenderPreservingAnchor(contentWidth: 510)
            await flushDocumentWork(store)
            XCTAssertEqual(store.currentLiveAnchor, anchor)
            XCTAssertTrue(topParagraph(view)?.hasPrefix(label) == true, topParagraph(view) ?? "No viewport")
            for mode in [MarkdownWorkspaceMode.source, .live] {
                store.sourceEditor.selectMode(mode)
                var stable = 0
                let restored = await waitUntil {
                    panel.contentView?.layoutSubtreeIfNeeded()
                    guard (view.livePreview != nil) == (mode == .live), topParagraph(view)?.hasPrefix(label) == true else {
                        stable = 0
                        return false
                    }
                    stable += 1
                    return stable >= 4
                }
                XCTAssertTrue(restored, topParagraph(view) ?? "No viewport")
                XCTAssertEqual(view.selectedRange().location, 0)
            }
            try await scrollToParagraph("Paragraph 75 ", in: view)
            store.saveImmediately()
            let document = try XCTUnwrap(store.loadedDocument)
            let location = try XCTUnwrap(store.initialEditorSelection(for: document)).location
            XCTAssertEqual(location, (document.sourceText as NSString).range(of: "Paragraph 75 ").location)
            view.setSelectedRange(NSRange(location: location + 10, length: 0))
            panel.makeFirstResponder(view)
            try await scrollToParagraph("Paragraph 75 ", in: view)
            view.insertText("new ", replacementRange: view.selectedRange())
            store.sourceEditor.save()
            let saved = await store.sourceEditor.flushPendingDraft()
            XCTAssertTrue(saved)
            await flushDocumentWork(store)
            let refreshed = try XCTUnwrap(store.loadedDocument)
            XCTAssertTrue(refreshed.sourceText.contains("Paragraph new 75 "))
            XCTAssertEqual(store.initialEditorSelection(for: refreshed)?.location, location)
        }
    }

    func testLeavingLiveFlushesTheLastScrollBeforeOpeningAnotherNote() async throws {
        let body = (1...110).map { "Paragraph \($0) **field notes**\n\n" }.joined()
        try await withLiveWorkspace(body) { store, view, _, url in
            let note = try XCTUnwrap(store.currentDocumentID)
            try writeUTF8("# Another", to: "another.md", in: url.deletingLastPathComponent())
            // Leave before the editor's scroll debounce fires.
            try await scrollToParagraph("Paragraph 30 ", in: view)
            store.openDocument(DocumentID(libraryID: note.libraryID, relativePath: "another.md"))
            await flushDocumentWork(store)
            XCTAssertEqual(store.loadedDocument?.id.relativePath, "another.md")
            let left = try await store.readingPositions.anchor(for: note)
            XCTAssertEqual(left?.snippet.hasPrefix("Paragraph 30 "), true, left?.snippet ?? "No saved position")
        }
    }

    func testReadingPositionsInRepeatedAndFormattedProseKeepTheirSection() async throws {
        let source = (1...80).map {
            "## Step \($0)\n\n**Status** done for item, see [the full guide](https://example.com/long/path/\($0)/index.html).\n\nNo open questions remain here today.\n\n"
        }.joined()
        try await withLiveWorkspace(source) { store, _, _, _ in
            store.sourceEditor.selectMode(.read)
            let ready = await waitUntil { !store.sourceEditor.isEditing }
            XCTAssertTrue(ready)
            await flushDocumentWork(store)
            let text = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
            let document = try XCTUnwrap(store.loadedDocument)
            let start = text.range(of: "Step 60").location
            let end = text.range(of: "Step 61").location
            guard start != NSNotFound, end != NSNotFound, start < end else {
                return XCTFail("Steps 60 and 61 must be rendered in order, not at \(start) and \(end)")
            }
            let section = (source as NSString).range(of: "## Step 60").location..<(source as NSString).range(of: "## Step 61").location
            for (needle, paragraph) in [("No open questions", "No open questions remain"), ("Status", "**Status** done for item")] {
                let match = text.range(of: needle, range: NSRange(location: start, length: end - start))
                guard match.location != NSNotFound else { return XCTFail("\(needle) is missing from Step 60") }
                store.reportReadingPosition(characterOffset: match.location, scrollFraction: 0.75)
                let target = try XCTUnwrap(store.initialEditorSelection(for: document)).location
                guard section.contains(target) else { return XCTFail("\(needle) mapped to \(target), outside Step 60 at \(section)") }
                let line = (source as NSString).paragraphRange(for: NSRange(location: target, length: 0))
                XCTAssertTrue((source as NSString).substring(with: line).hasPrefix(paragraph), needle)
            }
        }
    }

    func testRepeatedOutlineJumpsAndFindWithFocusInSearchField() async throws {
        let source = "| Lens | Note |\n|---|---|\n| wide | alpha |\n| tele | needle |\n\nSee [details](hidden.md)\n\n"
            + (1...80).map { "## Step \($0)\n\nDescription\n\n" }.joined()
        try await withLiveWorkspace(source) { store, view, panel, _ in
            XCTAssertTrue(panel.makeFirstResponder(view))
            let document = try XCTUnwrap(store.currentDocumentID)
            store.focusedLibraryItem = LibraryTarget(id: DocumentID(libraryID: document.libraryID, relativePath: "Trips"), folder: true)
            store.openFind()
            XCTAssertNil(store.focusedLibraryItem)
            let ready = await waitUntil { view.enclosingScrollView?.isFindBarVisible == true }
            XCTAssertTrue(ready)
            let bar = try XCTUnwrap(view.enclosingScrollView?.findBarView)
            let focused = await settled(panel) { (panel.firstResponder as? NSView)?.isDescendant(of: bar) == true }
            XCTAssertTrue(focused, "Find must focus its search field, not \(String(describing: panel.firstResponder)).")
            for match in ["needle", "hidden.md"] {
                let result = (source as NSString).range(of: match)
                view.setSelectedRange(result)
                let frame = try XCTUnwrap(view.livePreview?.glyphRect(at: result.location))
                XCTAssertGreaterThan(frame.width, 0)
                XCTAssertGreaterThan(frame.height, 5)
            }
            let heading = try XCTUnwrap(store.loadedDocument?.outline.first { $0.title == "Step 60" })
            for mode in [MarkdownWorkspaceMode.live, .source] {
                store.sourceEditor.selectMode(mode)
                let switched = await waitUntil {
                    panel.contentView?.layoutSubtreeIfNeeded()
                    return (view.livePreview != nil) == (mode == .live)
                }
                XCTAssertTrue(switched)
                for pass in 1...2 {
                    view.scroll(.zero)
                    XCTAssertEqual(view.visibleRect.minY, 0, accuracy: 1)
                    store.jumpToHeading(heading)
                    try await expectVisible((source as NSString).range(of: "## Step 60").location, "\(mode) jump \(pass)", view, in: panel)
                }
            }
        }
    }

    func testResearchCitationFromWholeLiveBullet() async throws {
        let bullet = "- Aurora’s are green?"
        let disk = "# Sky 🌌\n\n" + bullet + "\n- Next"
        try await withLiveWorkspace(disk) { store, view, _, url in
            let range = (view.string as NSString).range(of: bullet + "\n")
            view.setSelectedRange(range)
            store.researchSelection()
            let research = try XCTUnwrap(store.passageResearch)
            XCTAssertEqual(research.selection, range)
            XCTAssertEqual(research.query, bullet)
            let source = ResearchSource(url: URL(string: "https://sky.example")!, title: "Sky")
            research.results = [source, source]
            store.cite(source, at: 1)
            let finished = await waitUntil { research.pending == nil }
            XCTAssertTrue(finished)
            XCTAssertEqual(research.resultIndex, 1)
            XCTAssertEqual(research.citationResult, .added)
            XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), " [Sky](https://sky.example)")
            XCTAssertEqual(view.string, disk.replacingOccurrences(of: bullet, with: bullet + " [Sky](https://sky.example)"))
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), disk)
            store.cite(source, at: 0)
            XCTAssertEqual(research.resultIndex, 0)
            XCTAssertEqual(research.citationResult, .alreadyLinked)
            let event = try XCTUnwrap(research.feedbackID)
            store.cite(source, at: 0)
            XCTAssertNotEqual(research.feedbackID, event)
            view.undoManager?.undo()
            XCTAssertNil(research.citationResult)
            XCTAssertEqual(view.string, disk)
            store.closeResearch()
        }
    }

    func testResearchCitationRefusesUnsafeBulletAndMovedSelection() async throws {
        let disk = "- [ ] Check the sky\n- Green light"
        try await withLiveWorkspace(disk) { store, view, _, _ in
            let source = ResearchSource(url: URL(string: "https://sky.example")!, title: "Sky")
            view.setSelectedRange((disk as NSString).range(of: "- [ ] Check the sky"))
            store.researchSelection()
            let research = try XCTUnwrap(store.passageResearch)
            research.results = [source]
            store.cite(source)
            XCTAssertEqual(research.resultIndex, 0)
            guard case .failed = research.citationResult else { return XCTFail("Expected a copy option") }
            XCTAssertNil(research.pending)

            // Start from a passage that accepts a citation, so only the moved selection can refuse it.
            let bullet = (disk as NSString).range(of: "- Green light")
            view.setSelectedRange(bullet)
            store.researchSelection()
            let safe = try XCTUnwrap(store.passageResearch)
            XCTAssertFalse(safe === research)
            safe.results = [source]
            view.setSelectedRange((disk as NSString).range(of: "- [ ] Check the sky"))
            store.cite(source)
            XCTAssertEqual(safe.citationResult, .failed("Select the passage again and choose Use Selection."))
            XCTAssertNil(safe.pending)
            XCTAssertEqual(view.string, disk)
            view.setSelectedRange(bullet)
            store.cite(source)
            let cited = await waitUntil { safe.pending == nil }
            XCTAssertTrue(cited)
            XCTAssertEqual(safe.citationResult, .added)
            XCTAssertEqual(view.string, disk + " [Sky](https://sky.example)")
            view.undoManager?.undo()
            XCTAssertEqual(view.string, disk)

            view.setSelectedRange((disk as NSString).range(of: "- [ ] Check the sky"))
            store.researchSelection()
            XCTAssertTrue(store.passageResearch?.message?.contains("can’t add") == true)
            XCTAssertEqual(view.string, disk)
            store.closeResearch()
        }
    }

    func testResearchCitationReusesSearchAndProtectsCoveredDraft() async throws {
        let disk = "Green light."
        try await withLiveWorkspace(disk) { store, view, panel, _ in
            store.sourceEditor.session.startAutosaving(after: .seconds(30))
            panel.setContentSize(NSSize(width: 640, height: 600))
            view.setSelectedRange(NSRange(location: 0, length: disk.utf16.count))
            store.researchSelection()
            let research = try XCTUnwrap(store.passageResearch)
            let first = ResearchSource(url: URL(string: "https://one.example")!, title: "One")
            let second = ResearchSource(url: URL(string: "https://two.example")!, title: "Two")
            research.results = [first, second]
            let covered = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.researchCovered
            }
            XCTAssertTrue(covered)
            XCTAssertFalse(view.acceptsFirstResponder)
            store.cite(first)
            let cancelledID = try XCTUnwrap(research.pending?.id)
            research.cancelCitation()
            await store.insertPendingCitation(id: cancelledID)
            XCTAssertEqual(view.string, disk)
            store.cite(first)
            let inserted = await waitUntil { research.pending == nil }
            XCTAssertTrue(inserted)
            XCTAssertTrue(view.string.contains("[One]"), research.citationResult?.text ?? "")
            let uncitedRevision = research.revision
            await store.sourceEditor.session.flushAutosave()
            XCTAssertNotEqual(research.revision, uncitedRevision)
            let refreshed = await waitUntil { store.loadedDocument?.contentRevision == research.revision }
            XCTAssertTrue(refreshed)
            store.cite(second)
            let added = await waitUntil { research.pending == nil }
            XCTAssertTrue(added)
            // Each link goes right after the selected words, so the newest comes first.
            let cited = disk + " [Two](https://two.example) [One](https://one.example)"
            XCTAssertEqual(view.string, cited, research.citationResult?.text ?? "")
            XCTAssertEqual(store.passageResearch?.results, [first, second])
            store.cite(first)
            XCTAssertNil(research.pending)
            XCTAssertEqual(research.citationResult, .alreadyLinked)
            XCTAssertEqual(view.string, cited)
            view.setSelectedRange(NSRange(location: 0, length: 5))
            store.researchSelection()
            XCTAssertEqual(store.passageResearch?.query, disk)
            XCTAssertEqual(store.passageResearch?.results, [first, second])
            store.closeResearch()
        }
    }

    func testResearchAfterAutosaveUsesTheEditorRevisionWhileTheReaderCatchesUp() async throws {
        try await withLiveWorkspace("Light.") { store, view, panel, _ in
            let previous = try XCTUnwrap(store.loadedDocument)
            store.sourceEditor.session.startAutosaving(after: .seconds(30))
            panel.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: 0, length: 0))
            XCTAssertTrue(view.insertPlainLFText("Green "))
            await store.sourceEditor.session.flushAutosave()
            await store.loadTask?.value
            let saved = try XCTUnwrap(store.loadedDocument)
            XCTAssertNotEqual(previous.contentRevision, saved.contentRevision)
            // Reproduce a slow reader reload without depending on timing.
            store.loadedDocument = previous
            view.setSelectedRange(NSRange(location: 0, length: 5))
            store.researchSelection()
            let research = try XCTUnwrap(store.passageResearch)
            XCTAssertEqual(research.revision, saved.contentRevision)
            store.cite(ResearchSource(url: URL(string: "https://sky.example")!, title: "Sky"))
            let inserted = await waitUntil { research.pending == nil }
            XCTAssertTrue(inserted)
            XCTAssertEqual(research.citationResult, .added)
            XCTAssertTrue(view.string.contains("[Sky]"), research.citationResult?.text ?? "")
            store.loadedDocument = saved
            store.closeResearch()
        }
    }

    func testResearchCitationRefusesMarkedTextAndCancelledCheck() async throws {
        let disk = "Green light."
        try await withLiveWorkspace(disk) { store, view, panel, _ in
            panel.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: 0, length: disk.utf16.count))
            store.researchSelection()
            let research = try XCTUnwrap(store.passageResearch)
            let source = ResearchSource(url: URL(string: "https://sky.example")!, title: "Sky")
            let task = Task {
                store.cite(source)
                guard let requestID = research.pending?.id else { return XCTFail("Missing citation") }
                await store.insertPendingCitation(id: requestID)
            }
            task.cancel()
            await task.value
            XCTAssertNil(research.pending)
            XCTAssertEqual(view.string, disk)
            view.setMarkedText(disk, selectedRange: NSRange(location: 0, length: disk.utf16.count),
                               replacementRange: NSRange(location: 0, length: disk.utf16.count))
            XCTAssertTrue(view.hasMarkedText())
            store.cite(source)
            let refused = await waitUntil { research.pending == nil }
            XCTAssertTrue(refused)
            XCTAssertEqual(view.string, disk)
            XCTAssertTrue(view.hasMarkedText())
            view.unmarkText()
            store.closeResearch()
        }
    }

    func testResearchCitationFromReadOpensSourceAndKeepsTheClaim() async throws {
        let claim = "Green light comes from oxygen."
        let disk = "# Aurora\n\n" + claim
        try await withLiveWorkspace(disk) { store, editor, panel, url in
            let session = ReviewInspectorDraftSession()
            let container = ReaderContainerView(store: store, reviewDraftSession: session)
            store.selectInspector(.review, pin: true)
            panel.makeFirstResponder(editor)
            editor.setSelectedRange((editor.string as NSString).range(of: claim))
            let editorReady = await waitUntil { store.canResearchSelection }
            XCTAssertTrue(editorReady)
            XCTAssertNil(container.reviewResearchAction, "Review must not research an editor selection.")
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            store.sourceEditor.selectMode(.read)
            let ready = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                return store.passageSelection.linkView?.string.contains(claim) == true && store.passageSelection.isReady
            }
            XCTAssertTrue(ready)
            let reader = try XCTUnwrap(store.passageSelection.linkView)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.makeFirstResponder(reader)
            reader.setSelectedRange(NSRange(location: 0, length: 0))
            XCTAssertNil(container.reviewResearchAction)
            let selection = (reader.string as NSString).range(of: claim)
            reader.setSelectedRange(selection)
            let selected = await waitUntil {
                store.canResearchSelection && store.documentReview.state.activeSelectionForCurrentDocument != nil
            }
            XCTAssertTrue(selected)
            let state = store.documentReview.state
            let research = try XCTUnwrap(container.reviewResearchAction)
            let inspector = ReviewInspectorView(
                colors: store.activeThemeSnapshot.colors, state: state, draftSession: session, researchSelection: research
            ) { _ in XCTFail("Unexpected annotation") }
            let actions = inspector.selectionActions(document: try XCTUnwrap(state.document),
                                                     selection: try XCTUnwrap(state.activeSelectionForCurrentDocument))
            let width = ReaderWorkspaceLayout.reviewInspectorMinWidth - 24
            let size = NSHostingController(rootView: actions).sizeThatFits(in: CGSize(width: width, height: 100))
            XCTAssertLessThanOrEqual(size.width, width)
            XCTAssertTrue(actions.canResearch)
            XCTAssertEqual(store.selectedInspectorTab, .review)
            XCTAssertNil(store.passageResearch)
            actions.onAction(.research)
            let shown = await waitUntil { store.passageResearch?.query == claim }
            XCTAssertTrue(shown)
            XCTAssertNil(container.reviewResearchAction)
            XCTAssertEqual(store.passageResearch?.searching, false)
            XCTAssertNil(store.passageResearch?.results)
            store.closeResearch()
            await Task.yield()
            XCTAssertEqual(reader.selectedRange(), selection)
            store.researchSelection()
            let reopened = await waitUntil { store.passageResearch?.query == claim }
            XCTAssertTrue(reopened)

            // Click elsewhere while Research is open. Closing returns to the claim.
            reader.setSelectedRange(NSRange(location: 0, length: 0))
            XCTAssertTrue(panel.makeFirstResponder(nil))
            XCTAssertNotEqual(reader.selectedRange(), selection)
            XCTAssertFalse(panel.firstResponder === reader)
            store.closeResearch()
            let restored = await settled(panel) {
                reader.selectedRange() == selection && panel.firstResponder === reader && store.canResearchSelection
            }
            XCTAssertTrue(restored)
            store.researchSelection()
            let resumed = await waitUntil { store.passageResearch?.query == claim }
            XCTAssertTrue(resumed)
            store.cite(ResearchSource(url: URL(string: "https://example.org")!, title: "Sky"))
            let inserted = await waitUntil { store.sourceEditor.text == disk + " [Sky](https://example.org)" }
            XCTAssertTrue(inserted, store.passageResearch?.citationResult?.text ?? "Draft did not open")
            XCTAssertEqual(store.sourceEditor.mode, .source)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), disk)
        }
    }

    func testResearchCitationPreservesUnsavedTextAndUndoAndRefusesChangedFile() async throws {
        let disk = "Green light."
        try await withLiveWorkspace(disk) { store, view, panel, url in
            let source = ResearchSource(url: URL(string: "https://example.org")!, title: "Sky")
            panel.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: 0, length: 0))
            XCTAssertTrue(view.insertPlainLFText("Unsaved. "))
            // Typing and clicking Cite are separate AppKit events. Let the implicit
            // typing group finish before simulating the next user action.
            let finishedTyping = await waitUntil { view.undoManager?.groupingLevel == 0 }
            XCTAssertTrue(finishedTyping)
            let draft = view.string
            view.setSelectedRange((draft as NSString).range(of: disk))
            store.researchSelection()
            XCTAssertEqual(store.passageResearch?.query, disk)
            store.cite(source)
            let inserted = await waitUntil { store.passageResearch?.pending == nil }
            XCTAssertTrue(inserted)
            XCTAssertEqual(store.sourceEditor.text, draft + " [Sky](https://example.org)")
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), disk)
            view.undoManager?.undo()
            XCTAssertEqual(view.string, draft)
            XCTAssertNil(store.passageResearch?.citationResult)

            view.setSelectedRange((draft as NSString).range(of: disk))
            store.researchSelection()
            try "Changed externally".write(to: url, atomically: true, encoding: .utf8)
            store.cite(source)
            let refused = await waitUntil { store.passageResearch?.citationResult != nil }
            XCTAssertTrue(refused)
            XCTAssertEqual(view.string, draft)
            store.closeResearch()
        }
    }

    func testLiveTaskKeyboardAndAccessibilityActionsUseTheEditorUndoStack() async throws {
        let source = "  - [ ] Plan\n\n```md\n- [ ] code\n```\n"
        try await withLiveWorkspace(source) { store, view, panel, _ in
            panel.makeFirstResponder(view)
            view.setSelectedRange((source as NSString).range(of: "Plan"))
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            XCTAssertTrue(view.performKeyEquivalent(with: event))
            let checked = source.replacingOccurrences(of: "[ ] Plan", with: "[x] Plan")
            XCTAssertEqual(view.string, checked)
            XCTAssertEqual(store.sourceEditor.text, checked)
            view.undoManager?.undo()
            XCTAssertEqual(view.string, source)
            view.setSelectedRange(NSRange(location: 5, length: 0))
            let action = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "Toggle Task" })
            XCTAssertEqual(action.handler?(), true)
            XCTAssertEqual(view.string, checked)
            XCTAssertEqual(store.sourceEditor.text, checked)
            view.undoManager?.undo()
            XCTAssertEqual(view.string, source)
            XCTAssertEqual(store.sourceEditor.text, source)
            view.undoManager?.redo()
            XCTAssertEqual(view.string, checked)

            view.setSelectedRange((checked as NSString).range(of: "code"))
            XCTAssertFalse(view.accessibilityCustomActions()?.contains { $0.name == "Toggle Task" } ?? false)
            XCTAssertFalse(view.livePreview?.toggleTaskAtSelection() ?? true)
            XCTAssertEqual(view.string, checked)
            store.sourceEditor.selectMode(.source)
            let switched = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.livePreview == nil
            }
            XCTAssertTrue(switched)
            view.setSelectedRange((checked as NSString).range(of: "Plan"))
            XCTAssertFalse(view.accessibilityCustomActions()?.contains { $0.name == "Toggle Task" } ?? false)
        }
    }

    func testLiveTableClickEditUndoAndSavePreserveMarkdown() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "settings.md")
        let original = "# Shoot\r\n\r\n| Lens | ISO |\r\n| --- | ---: |\r\n| **20 mm** | 1600 |  \r\n\r\nAfter"
        let url = try writeUTF8(original, to: id.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        let editor = store.sourceEditor
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = host
        defer { panel.contentView = nil }
        let view = try await openInLive(id, in: store, host: host)
        let preview = try XCTUnwrap(view.livePreview)
        panel.makeFirstResponder(view)
        let text = view.string as NSString
        let header = text.range(of: "| Lens").location
        let cell = text.range(of: "1600")
        let rect = try XCTUnwrap(preview.glyphRect(at: header))
        XCTAssertGreaterThan(rect.height, 50)
        XCTAssertTrue(preview.handleClick(at: NSPoint(x: rect.maxX - 20, y: rect.maxY - 12)))
        XCTAssertEqual(view.selectedRange().location, cell.location)
        XCTAssertLessThan(try XCTUnwrap(preview.glyphRect(at: header)).height, 50)
        XCTAssertFalse(editor.session.hasUnsavedChanges)
        view.insertText("3200", replacementRange: cell)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertGreaterThan(try XCTUnwrap(preview.glyphRect(at: header)).height, 50)
        XCTAssertTrue(editor.text.contains("3200"))
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(editor.text, original.replacingOccurrences(of: "\r\n", with: "\n"))
        undo.redo()
        XCTAssertTrue(editor.text.contains("3200"))
        editor.save()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        await flushDocumentWork(store)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original.replacingOccurrences(of: "1600", with: "3200"))
        XCTAssertEqual(editor.mode, .live)
        editor.selectMode(.read)
        _ = await editor.flushPendingDraft()
    }

    func testWorkspaceOpensInLiveAndSwitchesSourceWithoutReplacingTheEditor() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let url = try writeUTF8("# Trip\r\n\r\n- [ ] Pack\r\n## Route\r\nWalk [back](#trip)", to: "Trips/plan.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        let id = DocumentID(libraryID: library.id, relativePath: "Trips/plan.md")
        let editor = store.sourceEditor
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 940, height: 650), styleMask: .borderless,
                            backing: .buffered, defer: false)
        panel.contentView = host
        defer { panel.contentView = nil }

        let view = try await openInLive(id, in: store, host: host)
        XCTAssertEqual(editor.livePreviewDocument?.libraryRoot.standardizedFileURL.path, root.standardizedFileURL.path)
        XCTAssertEqual(view.string, "# Trip\n\n- [ ] Pack\n## Route\nWalk [back](#trip)")
        XCTAssertFalse(view.isRichText)
        XCTAssertNotNil(view.textLayoutManager)
        XCTAssertFalse(editor.session.hasUnsavedChanges)
        store.reportEditorReadingPosition(characterOffset: 8, scrollFraction: 0.4)
        XCTAssertEqual(store.initialEditorSelection(for: try XCTUnwrap(store.loadedDocument))?.location, 8)
        editor.find(.showFindPanel)
        let findReady = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return view.enclosingScrollView?.isFindBarVisible == true
        }
        XCTAssertTrue(findReady)
        panel.makeFirstResponder(view)
        let boxOffset = (view.string as NSString).range(of: "- [ ]").location
        let rect = try XCTUnwrap(view.livePreview?.glyphRect(at: boxOffset))
        XCTAssertTrue(view.livePreview?.handleClick(at: NSPoint(x: rect.midX, y: rect.midY)) == true)
        let changed = await waitUntil { editor.text.contains("- [x] Pack") }
        XCTAssertTrue(changed)
        XCTAssertEqual(view.selectedRange().location, (editor.text as NSString).range(of: "Pack").location)
        store.reportEditorReadingPosition(characterOffset: 8, scrollFraction: 0.4)
        XCTAssertTrue(store.currentLiveAnchor.snippet.isEmpty)
        XCTAssertEqual(editor.paneState?.saveState, .dirty)
        let selection = editor.selection
        let revision = editor.paneState?.undoResetRevision
        let preview = try XCTUnwrap(view.livePreview)
        editor.selectMode(.source)
        let switched = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return view.livePreview == nil
        }
        XCTAssertTrue(switched)
        XCTAssertTrue(sourceView(host) === view)
        XCTAssertEqual(view.selectedRange(), selection.nsRange)
        XCTAssertEqual(editor.paneState?.undoResetRevision, revision)
        XCTAssertEqual(view.string, editor.text)
        let undo = try XCTUnwrap(view.undoManager)
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertTrue(editor.text.contains("- [ ] Pack"))
        editor.selectMode(.live)
        let liveAgain = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return view.livePreview != nil
        }
        XCTAssertTrue(liveAgain)
        XCTAssertTrue(view.livePreview === preview, "Returning to Live should reuse cached diagrams.")
        XCTAssertTrue(undo.canRedo)
        undo.redo()
        XCTAssertTrue(editor.text.contains("- [x] Pack"))
        store.jumpToHeading(try XCTUnwrap(store.loadedDocument?.outline.last))
        XCTAssertEqual(editor.selection.location, (editor.text as NSString).range(of: "## Route").location)
        let linkOffset = (view.string as NSString).range(of: "back").location + 1
        let link = try XCTUnwrap(preview.glyphRect(at: linkOffset))
        XCTAssertTrue(preview.handleClick(at: NSPoint(x: link.midX, y: link.midY), openLink: view.onOpenLink))
        XCTAssertEqual(editor.selection.location, 0)
        XCTAssertEqual(editor.mode, .live)
        editor.save()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        await flushDocumentWork(store)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# Trip\r\n\r\n- [x] Pack\r\n## Route\r\nWalk [back](#trip)")
        XCTAssertEqual(editor.mode, .live)
        editor.selectMode(.read)
        _ = await editor.flushPendingDraft()
        await store.presentDefaultMarkdownMode()
        XCTAssertEqual(editor.mode, .read, "An explicit choice must survive a workspace remount.")
    }

    func testEmptyFragmentsGoToStartAndPreserveBack() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        for (name, suffix) in [("Start.md", ""), ("Other.md", "\n\n## Section")] {
            let id = DocumentID(libraryID: library.id, relativePath: name)
            _ = try writeUTF8("# Start\n\nA paragraph" + suffix, to: name, in: root)
            let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent(name + "-state"), libraries: [library])
            defer { store.shutdownMonitoring() }
            store.openDocument(id, targetSlug: "start")
            await flushDocumentWork(store)
            let rendered = try XCTUnwrap(store.renderedDocument)
            var anchor = rendered.makeReadingAnchor(atCharacterOffset: 8, scrollFraction: 0.5)
            anchor.viewport = .init(revision: try XCTUnwrap(store.loadedDocument).contentRevision, length: rendered.attributedString.length, lineY: 18)
            for link in ["#", name + "#"] {
                store.currentLiveAnchor = anchor
                store.handleLinkTap(rawHref: link)
                XCTAssertEqual(store.pendingScrollTarget, .characterOffset(0))
                XCTAssertNil(store.statusBanner)
                store.goBack()
                XCTAssertEqual(store.pendingScrollTarget, .anchor(anchor))
            }
            let editor = store.sourceEditor
            editor.selectMode(.live)
            let ready = await waitUntil { editor.mode == .live }
            XCTAssertTrue(ready)
            let origin = EditorSelection(location: 9, length: 2)
            editor.selection = origin
            for link in ["#", name + "#"] {
                store.handleLinkTap(rawHref: link)
                XCTAssertEqual(editor.selection, EditorSelection(location: 0))
                XCTAssertNil(store.statusBanner)
                store.goBack()
                XCTAssertEqual(editor.selection, origin)
            }
        }
    }

    func testInternalLinkHistoryRestoresInspectorAndEditingMode() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Start.md")
        let text = "# Start\n\n[second](#setup-1)\n\n## Setup\n\nFirst\n\n## Setup\n\nSecond"
        _ = try writeUTF8(text, to: id.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        store.openDocument(id, targetSlug: "start")
        await flushDocumentWork(store)
        store.selectInspector(.backlinks)
        store.backlinkNavigation.filter = "trip"
        store.backlinkNavigation.selectedID = "before"
        store.handleLinkTap(rawHref: "#setup-1")
        store.selectInspector(.outline)
        store.backlinkNavigation.filter = "other"
        store.backlinkNavigation.selectedID = "after"
        store.goBack()
        XCTAssertEqual(store.selectedInspectorTab, .backlinks)
        XCTAssertEqual(store.backlinkNavigation.filter, "trip")
        XCTAssertEqual(store.backlinkNavigation.selectedID, "before")
        store.goForward()
        XCTAssertEqual(store.selectedInspectorTab, .outline)
        XCTAssertEqual(store.backlinkNavigation.filter, "other")
        XCTAssertEqual(store.backlinkNavigation.selectedID, "after")

        let editor = store.sourceEditor
        editor.selectMode(.live)
        let opened = await waitUntil { editor.mode == .live }
        XCTAssertTrue(opened)
        let origin = EditorSelection(location: 2, length: 3)
        editor.selection = origin
        store.showOutline = false
        store.handleLinkTap(rawHref: "#setup-1")
        let second = (text as NSString).range(of: "## Setup", options: .backwards).location
        XCTAssertEqual(editor.selection.location, second)
        editor.selectMode(.source)
        store.selectInspector(.backlinks)
        store.goBack()
        XCTAssertEqual(editor.mode, .live)
        XCTAssertEqual(editor.selection, origin)
        XCTAssertFalse(store.showOutline)
        store.goForward()
        XCTAssertEqual(editor.mode, .source)
        XCTAssertEqual(editor.selection.location, second)
        XCTAssertEqual(store.selectedInspectorTab, .backlinks)
        XCTAssertTrue(store.showOutline)
        editor.text += "\n\n## Setup"
        store.handleLinkTap(rawHref: "#setup-2")
        XCTAssertEqual(editor.selection.location, text.utf16.count + 2)
        editor.text = "## Setup\n\n## Setup"
        store.handleLinkTap(rawHref: "#setup")
        XCTAssertEqual(editor.selection.location, 0)
        _ = await editor.flushPendingDraft()
    }

    func testModeHistoryRestoresTopParagraphAfterLayout() async throws {
        let body = (1...120).map { "Paragraph \($0) **field notes**\n\n" }.joined()
        let table = "| Time | Place |\n| --- | --- |\n" + String(repeating: "| Dawn | Ridge |\n", count: 12)
        let text = "Intro\n===\n\n## Setup\n\n" + table + "\n" + body + "## Setup\n\nEnd"
        try await withLiveWorkspace(text) { store, view, panel, _ in
            store.handleLinkTap(rawHref: "#setup")
            XCTAssertEqual(store.sourceEditor.selection.location, (text as NSString).range(of: "## Setup").location)
            try await scrollToParagraph("Paragraph 60 ", in: view)
            store.handleLinkTap(rawHref: "#setup-1")
            store.sourceEditor.selectMode(.source)
            let source = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.livePreview == nil && view.selectedRange().location == (text as NSString).range(of: "## Setup", options: .backwards).location
            }
            XCTAssertTrue(source)
            let destination = try XCTUnwrap(topParagraph(view))
            store.goBack()
            let back = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.livePreview != nil && topParagraph(view)?.hasPrefix("Paragraph 60 ") == true
            }
            XCTAssertTrue(back, "Returned to \(topParagraph(view) ?? "no paragraph")")
            store.goForward()
            let forward = await waitUntil {
                panel.contentView?.layoutSubtreeIfNeeded()
                return view.livePreview == nil && topParagraph(view) == destination
            }
            XCTAssertTrue(forward)
        }
    }

    func testBacklinkLabelsAndHeadingSurviveWidthChange() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Field Notes", rootPath: root.path)
        let start = DocumentID(libraryID: library.id, relativePath: "Dispatch.md")
        try writeUTF8("# Dispatch", to: start.relativePath, in: root)
        let longLabel = String(repeating: "exposure ", count: 10) + "notes"
        let body = "# Plan\n\n" + String(repeating: "A distant ridge.\n\n", count: 90) + """
        ## New settings

        [camera **table** 👩🏽‍🚀](Dispatch.md)

        [[Dispatch| lens ]]

        [\(longLabel)](Dispatch.md)
        """
        try writeUTF8(body, to: "Plan.md", in: root)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("index.sqlite"))
        _ = try await index.syncLibrary(library)
        let results = try await index.backlinks(libraryID: library.id, relativePath: start.relativePath, in: [library])
        let rows = SearchPresentationAdapter.makeBacklinkRowItems(from: results, libraryNamesByID: [:], targetLibraryID: library.id)
        XCTAssertEqual(rows.count, 3)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        store.documentsByLibrary[library.id] = try LibraryFileSystem.scanLibrary(library).get()
        store.openDocument(start)
        await flushDocumentWork(store)
        store.handleLinkTap(rawHref: try XCTUnwrap(WikiLink.matches("[[Plan#New settings|Exposure]]").first).href)
        await store.wikiTask?.value
        await flushDocumentWork(store)
        let original = try XCTUnwrap(store.renderedDocument)
        store.reRenderPreservingAnchor(contentWidth: 461)
        await flushDocumentWork(store)
        let rendered = try XCTUnwrap(store.renderedDocument)
        XCTAssertFalse(rendered.attributedString === original.attributedString, "The new width must render again.")
        let heading = try XCTUnwrap(rendered.heading(forSlug: "new-settings"))
        XCTAssertEqual(store.pendingScrollTarget, .characterOffset(heading.range.location))
        let text = rendered.attributedString.string as NSString
        for (row, expected) in zip(rows, ["camera table 👩🏽‍🚀", "lens", longLabel]) {
            let occurrence = try XCTUnwrap(row.occurrence)
            let range = try XCTUnwrap(rendered.backlinkRange(occurrence, revision: store.currentDocumentRevision))
            XCTAssertEqual(text.substring(with: range).trimmingCharacters(in: .whitespaces), expected)
            XCTAssertNil(rendered.backlinkRange(occurrence, revision: "stale"))
        }
    }

    func testBacklinksSelectTheIndexedLinkRatherThanIdenticalText() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Field Notes", rootPath: root.path)
        let start = DocumentID(libraryID: library.id, relativePath: "Dispatch.md")
        try writeUTF8("# Dispatch", to: start.relativePath, in: root)
        try writeUTF8("# Archive", to: "Archive.md", in: root)
        let link = "[camera table](Dispatch.md)"
        let body = """
        # One night, two peaks

        ## Compare the frames

        Check the camera table today.

        Check the [camera table](Archive.md) today.

        Check the [camera table](Dispatch.md) today.

        \(String(repeating: "🌠 After sunset\n\n", count: 90))

        Check the [[Dispatch|camera table]] today.

        | Equipment | Notes |
        | --- | --- |
        | Lens | \(link) |

        \(link)\(link)

        Check the [camera   table](Dispatch.md) today.
        """
        let url = try writeUTF8(body, to: "Shoot-Plan.md", in: root)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("index.sqlite"))
        _ = try await index.syncLibrary(library)
        let results = try await index.backlinks(libraryID: library.id, relativePath: start.relativePath, in: [library])
        let rows = SearchPresentationAdapter.makeBacklinkRowItems(from: results, libraryNamesByID: [:], targetLibraryID: library.id)
        XCTAssertEqual(rows.count, 6)
        XCTAssertEqual(rows.map(\.repetition), ["1 of 3", "2 of 3", nil, "1 of 2", "2 of 2", "3 of 3"])
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        store.openDocument(start)
        await flushDocumentWork(store)
        store.selectInspector(.backlinks)
        store.backlinkNavigation.filter = "camera"
        for (index, row) in rows.enumerated().reversed() {
            store.backlinkNavigation.selectedID = row.id
            store.openBacklink(row)
            await flushDocumentWork(store)
            let text = try XCTUnwrap(store.renderedDocument?.attributedString.string)
            let matches = try NSRegularExpression(pattern: #"camera\s+table"#).matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
            XCTAssertEqual(matches.count, 8)
            let expected = try XCTUnwrap(matches.dropFirst(index + 2).first?.range)
            XCTAssertEqual(store.find.matches, [expected])
            XCTAssertTrue(store.find.isBacklinkHighlight)
            if index == 0 {
                for step in [store.find.next, store.find.previous] {
                    store.pendingScrollTarget = .characterOffset(0)
                    let revision = store.scrollRequestRevision
                    step()
                    XCTAssertGreaterThan(store.scrollRequestRevision, revision)
                    XCTAssertEqual(store.pendingScrollTarget, .range(expected))
                    XCTAssertTrue(store.find.isBacklinkHighlight)
                }
                XCTAssertTrue(store.setShowSourceView(true))
                XCTAssertFalse(store.find.isBacklinkHighlight)
                XCTAssertTrue(store.find.matches.isEmpty)
                _ = store.setShowSourceView(false)
            } else if index == 3 {
                XCTAssertEqual(store.pendingScrollTarget, .range(expected))
                store.openFind()
                XCTAssertEqual(store.pendingScrollTarget, .range(expected))
                store.find.close()
                XCTAssertEqual(store.pendingScrollTarget, .range(expected))
            } else if index == 2 {
                store.find.updateQuery("camera")
                XCTAssertFalse(store.find.isBacklinkHighlight)
                XCTAssertGreaterThan(store.find.matches.count, 1)
                store.find.close()
            }
            if index == 1 {
                store.reRenderPreservingAnchor(contentWidth: 461)
                await flushDocumentWork(store)
                XCTAssertEqual(store.pendingScrollTarget, .characterOffset(expected.location))
                store.reportReadingPosition(characterOffset: 0, scrollFraction: 0)
                store.reRenderPreservingAnchor(contentWidth: 478)
                await flushDocumentWork(store)
                XCTAssertEqual(store.pendingScrollTarget, .characterOffset(0))
            }
            store.goBack()
            await flushDocumentWork(store)
            XCTAssertEqual(store.currentDocumentID, start)
            XCTAssertEqual(store.backlinkNavigation.selectedID, row.id)
            XCTAssertEqual(store.backlinkNavigation.filter, "camera")
        }
        let rewritten = body.replacingOccurrences(of: link, with: "[camera table](Archive.md)")
        try rewritten.write(to: url, atomically: true, encoding: .utf8)
        store.openBacklink(try XCTUnwrap(rows.first))
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id.relativePath, "Shoot-Plan.md")
        XCTAssertEqual(store.loadedDocument?.sourceText, rewritten)
        XCTAssertTrue(store.find.matches.isEmpty)
        XCTAssertFalse(store.find.isBacklinkHighlight)
    }

    func testLinkModesHistoryBacklinkAndMissingRecovery() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let start = DocumentID(libraryID: library.id, relativePath: "Dispatch.md")
        let target = DocumentID(libraryID: library.id, relativePath: "Shoot-Plan.md")
        let source = "# Dispatch\n\n[[Shoot-Plan]]"
        let url = try writeUTF8(source, to: start.relativePath, in: root)
        _ = try writeUTF8("# One night\n\n## Compare the frames\n\nCheck the [camera table](Dispatch.md) today.", to: target.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        store.documentsByLibrary[library.id] = try LibraryFileSystem.scanLibrary(library).get()
        let editor = store.sourceEditor
        func settle() async {
            await flushDocumentWork(store)
            await store.presentDefaultMarkdownMode()
        }
        store.openDocument(start, targetSlug: "dispatch")
        await settle()
        store.handleLinkTap(rawHref: try XCTUnwrap(WikiLink.matches("[[Shoot-Plan]]").first).href)
        await store.wikiTask?.value
        await settle()
        XCTAssertEqual(store.currentDocumentID, target)
        XCTAssertEqual(editor.mode, .read)
        store.goBack()
        await settle()
        XCTAssertEqual(store.currentDocumentID, start)
        XCTAssertEqual(editor.mode, .read)
        store.offlineLibraryIDs.insert(library.id)
        store.handleLinkTap(rawHref: "Shoot-Plan.md")
        XCTAssertEqual(store.linkFeedback.reference?.name, "Shoot-Plan.md")
        store.offlineLibraryIDs.remove(library.id)
        let missing = try XCTUnwrap(WikiLink.matches("[[Images/Lost frame.png|photo]]").first)
        store.handleLinkTap(rawHref: missing.href)
        await store.wikiTask?.value
        let failure = try XCTUnwrap(store.linkFeedback.reference)
        XCTAssertEqual(failure.kind, "Attachment")
        store.recoverReference(failure, search: true)
        XCTAssertEqual(store.searchQuery, "Lost frame")
        XCTAssertEqual(store.searchScope, .library(library.id))
        XCTAssertNil(store.linkFeedback.reference)
        store.handleLinkTap(rawHref: try XCTUnwrap(WikiLink.matches("[[Restored]]").first).href)
        await store.wikiTask?.value
        let lostNote = try XCTUnwrap(store.linkFeedback.reference)
        _ = try writeUTF8("# Back", to: "Folder/Restored.md", in: root)
        store.recoverReference(lostNote, search: false)
        await store.wikiTask?.value
        await settle()
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Folder/Restored.md")
        store.goBack()
        await settle()
        store.handleLinkTap(rawHref: "Missing.md")
        let unavailable = try XCTUnwrap(store.linkFeedback.reference)
        _ = try writeUTF8("# Found", to: "Missing.md", in: root)
        store.recoverReference(unavailable, search: false)
        await settle()
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Missing.md")
        store.goBack()
        await settle()
        editor.selectMode(.live)
        let opened = await waitUntil { editor.mode == .live }
        XCTAssertTrue(opened)
        editor.selection = EditorSelection(location: 2, length: 4)
        store.handleLinkTap(rawHref: "Shoot-Plan.md#compare-the-frames")
        await settle()
        XCTAssertEqual(editor.mode, .read)
        store.goBack()
        await settle()
        let returned = await waitUntil { editor.mode == .live }
        XCTAssertTrue(returned)
        XCTAssertEqual(editor.selection, EditorSelection(location: 2, length: 4))
        store.handleLinkTap(rawHref: "#dispatch")
        XCTAssertEqual(editor.selection.location, 0)
        editor.selectMode(.read)
        _ = await editor.flushPendingDraft()
        store.goBack()
        await settle()
        let restored = await waitUntil { editor.mode == .live }
        XCTAssertTrue(restored)
        XCTAssertEqual(editor.selection, EditorSelection(location: 2, length: 4))
        store.selectInspector(.backlinks)
        store.backlinkNavigation.filter = "camera"
        store.backlinkNavigation.selectedID = "mention"
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("index.sqlite"))
        _ = try await index.syncLibrary(library)
        let results = try await index.backlinks(libraryID: library.id, relativePath: start.relativePath, in: [library])
        let row = try XCTUnwrap(SearchPresentationAdapter.makeBacklinkRowItems(from: results, libraryNamesByID: [:], targetLibraryID: library.id).first)
        store.openBacklink(row)
        await settle()
        XCTAssertEqual(store.currentDocumentID, target)
        XCTAssertEqual(editor.mode, .read)
        let range = try XCTUnwrap(store.find.matches.first)
        let text = try XCTUnwrap(store.renderedDocument?.attributedString.string)
        XCTAssertEqual((text as NSString).substring(with: range), "camera table")
        store.goBack()
        await settle()
        XCTAssertEqual(store.backlinkNavigation.filter, "camera")
        XCTAssertEqual(store.backlinkNavigation.selectedID, "mention")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), source)
    }

    func testLinkChoiceLabelsOmitSharedFolderTail() {
        let library = UUID()
        let regions = ["East Greenland", "Northern Iceland", "Southern Iceland"]
        let ids = regions.map { DocumentID(libraryID: library, relativePath: "Trips/\($0)/Field team/Photography/Equipment.md") }
        let labels = DocumentLocations(groups: [ids])
        XCTAssertEqual(ids.map { labels.location($0) }, regions)
    }

    func testSavedViewportAndOutlineRestoreTheSameRepeatedSection() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let note = DocumentID(libraryID: library.id, relativePath: "Tides.md")
        let section = "## Survey\n\n🪸 Low tide\n\n"
        let source = "# Coast\n\n" + section + section
        _ = try writeUTF8(source, to: note.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        await openAndLoad(note, in: store)
        let rendered = try XCTUnwrap(store.renderedDocument)
        let revision = try XCTUnwrap(store.loadedDocument?.contentRevision)
        let length = rendered.attributedString.length
        let offset = (rendered.attributedString.string as NSString).range(of: "Low tide", options: .backwards).location
        var anchor = rendered.makeReadingAnchor(atCharacterOffset: offset, scrollFraction: 0)
        anchor.snippet = "Coast"
        anchor.viewport = .init(revision: revision, length: length, lineY: 18)
        let (restored, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Reopened"), libraries: [library])
        defer { restored.shutdownMonitoring() }
        restored.openDocument(note, targetAnchor: anchor)
        await flushDocumentWork(restored)
        XCTAssertEqual(restored.pendingScrollTarget, .anchor(anchor))
        XCTAssertEqual(restored.activeHeadingID, try XCTUnwrap(restored.renderedDocument?.headings.last).id)

        restored.activeHeadingID = nil
        restored.restoreNavigation(.init(documentID: note, anchor: anchor, mode: .read))
        XCTAssertEqual(restored.activeHeadingID, try XCTUnwrap(restored.renderedDocument?.headings.last).id)

        anchor.viewport = .init(revision: revision, length: length + 1, lineY: 18)
        XCTAssertFalse(rendered.readingPosition(for: anchor, revision: revision, source: source).exact)
        anchor.viewport = .init(revision: revision, length: length, lineY: 18)
        anchor.characterOffset = length
        XCTAssertFalse(rendered.readingPosition(for: anchor, revision: revision, source: source).exact)
    }

    func testEditorPositionUsesNormalizedSourceBeforeRendering() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let note = DocumentID(libraryID: library.id, relativePath: "Tides.md")
        let source = "# Coast\n\n" + String(repeating: "**Wind**\n\n", count: 30)
            + "## Survey\n\n🪸 Low tide\n\n## Survey\n\n🪸 Low tide\n\n## End\n\nDone"
        _ = try writeUTF8(source.replacingOccurrences(of: "\n", with: "\r\n"), to: note.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        var anchor = ReadingAnchor(characterOffset: (source as NSString).range(of: "🪸", options: .backwards).location)
        anchor.coordinateSpace = .editor
        store.openDocument(note, targetAnchor: anchor)
        await flushDocumentWork(store)
        let rendered = try XCTUnwrap(store.renderedDocument)
        let offset = (rendered.attributedString.string as NSString).range(of: "🪸", options: .backwards).location
        XCTAssertEqual(store.pendingScrollTarget, .characterOffset(offset))
        XCTAssertEqual(store.activeHeadingID, rendered.headings[2].id)

        let loaded = try XCTUnwrap(store.loadedDocument)
        var reader = rendered.makeReadingAnchor(atCharacterOffset: offset, scrollFraction: 0)
        reader.viewport = .init(revision: loaded.contentRevision, length: rendered.attributedString.length, lineY: 20)
        store.currentLiveAnchor = reader
        XCTAssertEqual(store.initialEditorSelection(for: loaded)?.location, anchor.characterOffset)

        let removed = ReadingAnchor(snippet: "Vanished", characterOffset: offset, scrollFraction: 1)
        XCTAssertEqual(rendered.resolveCharacterOffset(for: removed), offset)
    }

    func testRelaunchKeepsTheTopEditorParagraphWithoutScrollingAgain() async throws {
        let prose = String(repeating: "The path follows the old coast road. ", count: 5)
        let source = (1...100).map { "## Paragraph \($0)\n\n\(prose)\n\n" }.joined()
        for mode in [MarkdownWorkspaceMode.live, .source] {
            try await withLiveWorkspace(source) { store, view, panel, _ in
                let label = "## Paragraph 50"
                try await scrollToParagraph(label, in: view)
                store.sourceEditor.selectMode(mode)
                let switched = await settled(panel) {
                    (view.livePreview != nil) == (mode == .live) && self.topParagraph(view)?.hasPrefix(label) == true
                }
                XCTAssertTrue(switched)
                store.saveImmediately()
                let expected = store.currentLiveAnchor
                let margin = try XCTUnwrap(expected.viewport?.lineY)
                panel.contentView = nil
                store.shutdownMonitoring()

                for _ in 0..<2 {
                    let reopened = AppStore(persistence: store.persistence, autoLaunchRestore: true)
                    defer { reopened.shutdownMonitoring() }
                    let reader = ReaderContainerView(store: reopened, reviewDraftSession: ReviewInspectorDraftSession())
                    let host = NSHostingView(rootView: reader.environment(AppSceneCoordinator()))
                    panel.contentView = host
                    await reopened.restoreOnLaunchTask?.value
                    await flushDocumentWork(reopened)
                    let positioned = await settled(panel) {
                        guard reopened.sourceEditor.mode == mode, let editor = sourceView(host),
                              editor.pendingPositionRestore == nil else { return false }
                        return self.topParagraph(editor)?.hasPrefix(label) == true
                    }
                    let editor = try XCTUnwrap(sourceView(host))
                    XCTAssertTrue(positioned, "\(mode) reopened at \(topParagraph(editor) ?? "no paragraph")")
                    let position = try XCTUnwrap(MarkdownViewport.capture(in: editor))
                    XCTAssertEqual(position.offset, expected.characterOffset)
                    XCTAssertEqual(position.y, margin, accuracy: 1)
                    reopened.saveImmediately()
                    XCTAssertEqual(reopened.currentLiveAnchor.characterOffset, expected.characterOffset)
                    XCTAssertEqual(try XCTUnwrap(reopened.currentLiveAnchor.viewport?.lineY), margin, accuracy: 1)
                    panel.contentView = nil
                }
            }
        }
    }

    func testSavedEditorPositionYieldsToScrollOrNewSelectionBeforeLayout() async throws {
        let body = (1...90).map { "Paragraph \($0) on the coastal path.\n\n" }.joined()
        try await withLiveWorkspace(body) { store, view, panel, _ in
            let placement = store.sourceEditor.readingPosition
            let scroll = try XCTUnwrap(view.enclosingScrollView)
            let target = (body as NSString).range(of: "Paragraph 60").location
            for liveScroll in [true, false] {
                placement.detach(view)
                view.setSelectedRange(NSRange(location: target, length: 0))
                view.scroll(.zero)
                store.reportEditorReadingPosition(characterOffset: target, scrollFraction: 0.6, lineY: 12)
                placement.attach(view)
                XCTAssertNotNil(view.pendingPositionRestore)
                if liveScroll {
                    NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                    XCTAssertNil(view.pendingPositionRestore)
                } else {
                    view.setSelectedRange(NSRange(location: 0, length: 0))
                }
                let settled = await settled(panel) { view.pendingPositionRestore == nil }
                XCTAssertTrue(settled)
                XCTAssertEqual(view.visibleRect.minY, 0, accuracy: 1)
            }
        }
    }

    func testSaveRefreshesAPreviouslySampledEditorLineWithoutAnotherScroll() async throws {
        let body = (1...90).map { "Paragraph \($0) on the coastal path.\n\n" }.joined()
        try await withLiveWorkspace(body) { store, view, panel, _ in
            let target = (body as NSString).range(of: "Paragraph 50")
            panel.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: NSMaxRange(target), length: 0))
            try await scrollToParagraph("Paragraph 50", in: view)
            store.saveImmediately()
            let initial = store.currentLiveAnchor
            XCTAssertEqual(initial.characterOffset, target.location)
            view.insertText(" here", replacementRange: view.selectedRange())
            XCTAssertTrue(store.sourceEditor.session.hasUnsavedChanges)
            store.saveImmediately()
            let top = view.visibleRect.minY
            guard case .saved(let result) = await store.sourceEditor.session.save() else {
                return XCTFail("Could not save the note")
            }
            store.saveImmediately()
            XCTAssertEqual(view.visibleRect.minY, top, accuracy: 1)
            XCTAssertNotEqual(initial.viewport?.revision, result.revision)
            XCTAssertEqual(store.currentLiveAnchor.viewport?.revision, result.revision)
            XCTAssertTrue(store.currentLiveAnchor.snippet.hasPrefix("Paragraph 50 here"))
            XCTAssertEqual(store.currentLiveAnchor.characterOffset, initial.characterOffset)
        }
    }

    func testLaunchResumesOnlyTheCurrentMarkdownModeAndPosition() async throws {
        for mode in [MarkdownWorkspaceMode.read, .live, .source] {
            let workspace = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let root = workspace.appendingPathComponent("Notes", isDirectory: true)
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let first = DocumentID(libraryID: library.id, relativePath: "a.md")
            let second = DocumentID(libraryID: library.id, relativePath: "b.md")
            _ = try writeUTF8("# One\n\nFirst paragraph\n\nSecond paragraph", to: first.relativePath, in: root)
            _ = try writeUTF8("# Two\n\nAnother document", to: second.relativePath, in: root)
            let (store, persistence, _) = try makeStore(appSupportDir: workspace, libraries: [library])
            await openAndLoad(first, in: store)
            await store.presentDefaultMarkdownMode()
            let started = await waitUntil { store.sourceEditor.mode == .live }
            XCTAssertTrue(started)
            store.sourceEditor.selectMode(mode)
            let switched = await waitUntil { store.sourceEditor.mode == mode }
            XCTAssertTrue(switched)
            await flushDocumentWork(store)
            if mode == .read {
                store.reportReadingPosition(characterOffset: 8, scrollFraction: 0.5)
            } else {
                store.reportEditorReadingPosition(characterOffset: 8, scrollFraction: 0.5)
            }
            let expected = store.currentLiveAnchor
            store.saveImmediately()
            store.shutdownMonitoring()

            let reopened = AppStore(persistence: persistence, autoLaunchRestore: true)
            defer { reopened.shutdownMonitoring() }
            await reopened.restoreOnLaunchTask?.value
            await flushDocumentWork(reopened)
            await reopened.presentDefaultMarkdownMode()
            let resumed = await waitUntil { reopened.sourceEditor.mode == mode }
            XCTAssertTrue(resumed, "Expected \(mode)")
            XCTAssertEqual(reopened.currentDocumentID, first)
            XCTAssertEqual(reopened.currentLiveAnchor, expected)
            if mode == .read {
                let rendered = try XCTUnwrap(reopened.renderedDocument)
                XCTAssertEqual(reopened.pendingScrollTarget, .characterOffset(rendered.resolveCharacterOffset(for: expected)))
            }
            await openAndLoad(second, in: reopened)
            await reopened.presentDefaultMarkdownMode()
            let live = await waitUntil { reopened.sourceEditor.mode == .live }
            XCTAssertTrue(live)
        }
    }

    func testMissingLibraryRetainsLatestModeForReconnectAndRelaunch() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "a.md")
        _ = try writeUTF8("# One\n\nFirst paragraph", to: id.relativePath, in: root)
        let (store, persistence, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        store.openDocument(id, targetSlug: "one")
        await flushDocumentWork(store)
        store.markLibraryOfflineForMissingRootSynchronously(libraryID: library.id, message: nil)
        store.saveImmediately()
        XCTAssertEqual(persistence.load().currentMarkdownMode, "read")
        store.offlineLibraryIDs.remove(library.id)
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        await store.presentDefaultMarkdownMode()
        XCTAssertEqual(store.sourceEditor.mode, .read)
        store.sourceEditor.selectMode(.source)
        let opened = await waitUntil { store.sourceEditor.mode == .source }
        XCTAssertTrue(opened)
        store.markLibraryOfflineForMissingRootSynchronously(libraryID: library.id, message: nil)
        store.saveImmediately()
        XCTAssertEqual(persistence.load().currentMarkdownMode, "source")
        store.shutdownMonitoring()

        let reopened = AppStore(persistence: persistence, autoLaunchRestore: true)
        defer { reopened.shutdownMonitoring() }
        await reopened.restoreOnLaunchTask?.value
        await flushDocumentWork(reopened)
        await reopened.presentDefaultMarkdownMode()
        let resumed = await waitUntil { reopened.sourceEditor.mode == .source }
        XCTAssertTrue(resumed)
    }

    func testOutlineJumpsToThirdHeadingDespiteNumberedTitle() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        for (titles, expected) in [(["Foo", "Foo", "Foo-1"], ["foo", "foo-1", "foo-1-1"]),
                                   (["Foo", "Foo-1", "Foo"], ["foo", "foo-1", "foo-2"])] {
            let note = DocumentID(libraryID: library.id, relativePath: "\(expected[2]).md")
            _ = try writeUTF8(titles.map { "# \($0)" }.joined(separator: "\n"), to: note.relativePath, in: root)
            store.openDocument(note)
            await flushDocumentWork(store)
            let outline = try XCTUnwrap(store.loadedDocument?.outline)
            XCTAssertEqual(outline.map(\.slug), expected)
            let third = try XCTUnwrap(outline.last)
            store.jumpToHeading(third)
            XCTAssertEqual(store.pendingScrollTarget, .headingID(third.id))
            let rendered = try XCTUnwrap(store.renderedDocument)
            let destination = try XCTUnwrap(rendered.headings.first { $0.id == third.id })
            XCTAssertEqual(destination, rendered.headings.last)
            XCTAssertEqual(rendered.heading(forSlug: expected[2]), destination)
        }
    }

    func testWhatsNewIgnoresReportsAndLateRenderRespectsNewHeading() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let note = DocumentID(libraryID: library.id, relativePath: "a.md")
        _ = try writeUTF8("# One\n\nFirst paragraph\n\n## Two\n\nSecond paragraph", to: note.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        store.openDocument(note, targetSlug: "one")
        await flushDocumentWork(store)
        store.isDistractionFree = true
        store.reportReadingPosition(characterOffset: 8, scrollFraction: 0.5)
        let expected = store.currentLiveAnchor
        store.openWhatsNew()
        store.reportReadingPosition(characterOffset: 0, scrollFraction: 0)
        await store.whatsNewRenderTask?.value
        store.closeWhatsNew()
        XCTAssertEqual(store.pendingScrollTarget, .anchor(expected))
        let saved = try await store.readingPositions.database.anchor(for: note)
        XCTAssertEqual(saved, expected)
        store.reRenderPreservingAnchor(contentWidth: 410)
        let heading = try XCTUnwrap(store.loadedDocument?.outline.last)
        store.jumpToHeading(heading)
        await store.renderTask?.value
        XCTAssertEqual(store.pendingScrollTarget, .headingID(heading.id))
    }

    func testDefaultModeRespectsReaderDestinationsAndNewDocumentsResetToLive() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let first = DocumentID(libraryID: library.id, relativePath: "a.md")
        let second = DocumentID(libraryID: library.id, relativePath: "b.md")
        _ = try writeUTF8("# One\n\nFirst", to: first.relativePath, in: root)
        _ = try writeUTF8("# Two\n\nSecond", to: second.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        let editor = store.sourceEditor
        store.openDocument(first, targetSlug: "one")
        await flushDocumentWork(store)
        await store.presentDefaultMarkdownMode()
        XCTAssertEqual(editor.mode, .read)
        editor.selectMode(.source)
        let opened = await waitUntil { editor.mode == .source }
        XCTAssertTrue(opened)
        XCTAssertNil(editor.livePreviewDocument)
        editor.text = "# One\n\nunsaved"
        await openAndLoad(second, in: store)
        await store.presentDefaultMarkdownMode()
        let live = await waitUntil { editor.mode == .live }
        XCTAssertTrue(live)
        XCTAssertEqual(editor.text, "# Two\n\nSecond")
        editor.text += " draft"
        store.openSearchResult(SearchResultRowItem(
            documentID: second, title: "Two", libraryName: "Notes", snippet: "Second",
            highlights: [.init(location: 0, length: 6)]
        ))
        await flushDocumentWork(store)
        await editor.waitForDraftProbe()
        await store.presentDefaultMarkdownMode()
        XCTAssertEqual(editor.mode, .read)
        XCTAssertEqual(store.find.matches.count, 1)
        XCTAssertTrue(editor.hasRecoverableDraft)
        await openAndLoad(first, in: store)
        await store.presentDefaultMarkdownMode()
        XCTAssertTrue(editor.hasRecoverableDraft)
        XCTAssertEqual(editor.mode, .read)
        _ = await editor.flushPendingDraft()
    }

    // MARK: - Eligibility & Safety Gating

    func testCanBeginEditingGatesHTMLTruncatedInvalidOfflineAndExcludedDocuments() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorGating")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Editable Note\n\nBody text.\n", to: "note.md", in: libraryRoot)
        _ = try writeUTF8("<!doctype html><html><body><p>Report</p></body></html>", to: "report.html", in: libraryRoot)
        _ = try writeData(Data([0xFF, 0xFE, 0x00, 0x80]), to: "invalid.md", in: libraryRoot)
        _ = try writeData(
            Data(repeating: 0x61, count: DocumentLoader.defaultMaxRenderBytes + 128),
            to: "huge.md",
            in: libraryRoot
        )
        _ = try writeUTF8("# Excluded\n", to: "private/secret.md", in: libraryRoot)

        let library = LibraryRecord(
            displayName: "Notes",
            rootPath: libraryRoot.path,
            exclusions: ["private"]
        )
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let editor = store.sourceEditor

        // Opening runs in a task, so refusal is only known once it settles.
        func assertEditingRefused(_ id: DocumentID, line: UInt = #line) async {
            XCTAssertEqual(store.loadedDocument?.id, id, line: line)
            XCTAssertFalse(editor.canBeginEditing, line: line)
            editor.beginEditing()
            await editor.waitForEditorOpen()
            XCTAssertFalse(editor.isEditing, line: line)
            XCTAssertNil(editor.paneState, line: line)
        }

        // No document selected.
        XCTAssertFalse(editor.canBeginEditing)
        XCTAssertFalse(editor.isEditing)
        XCTAssertNil(editor.paneState)

        let noteID = DocumentID(libraryID: library.id, relativePath: "note.md")
        await openAndLoad(noteID, in: store)
        XCTAssertTrue(editor.canBeginEditing)

        let htmlID = DocumentID(libraryID: library.id, relativePath: "report.html")
        editor.documentWillChange()
        await openAndLoad(htmlID, in: store)
        await assertEditingRefused(htmlID)

        // Invalid UTF-8 Markdown -> never editable.
        let invalidID = DocumentID(libraryID: library.id, relativePath: "invalid.md")
        editor.documentWillChange()
        await openAndLoad(invalidID, in: store)
        await assertEditingRefused(invalidID)

        // Oversized / truncated Markdown -> never editable.
        let hugeID = DocumentID(libraryID: library.id, relativePath: "huge.md")
        editor.documentWillChange()
        await openAndLoad(hugeID, in: store)
        await assertEditingRefused(hugeID)

        editor.documentWillChange()
        await openAndLoad(noteID, in: store)
        XCTAssertTrue(editor.canBeginEditing)

        // An excluded path never opens, so the note stays selected.
        await openAndLoad(DocumentID(libraryID: library.id, relativePath: "private/secret.md"), in: store)
        XCTAssertEqual(store.loadedDocument?.id, noteID)
        XCTAssertTrue(editor.canBeginEditing)

        // Exclude the loaded note itself to reach the editor's own check.
        let index = try XCTUnwrap(store.libraries.firstIndex { $0.id == library.id })
        store.libraries[index].exclusions = ["private", "note.md"]
        await assertEditingRefused(noteID)
        store.libraries[index].exclusions = library.exclusions
        XCTAssertTrue(editor.canBeginEditing)

        store.offlineLibraryIDs.insert(library.id)
        editor.libraryDidChange(library.id)
        XCTAssertFalse(editor.canBeginEditing)
    }

    // MARK: - Exact Bytes, Human Save, Reload Preservation & No Implicit Agent Submission

    func testOpenCloseWithoutEditsPreservesExactBytesAndCreatesNoDraft() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorZeroTouch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        // UTF-8 BOM + CRLF + no trailing newline.
        var exactBytes = Data([0xEF, 0xBB, 0xBF])
        exactBytes.append(Data("# Plan\r\n\r\nUntouched paragraph".utf8))
        let fileURL = try writeData(exactBytes, to: "plan.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing && editor.paneState != nil }
        XCTAssertTrue(opened)
        XCTAssertEqual(editor.text, "# Plan\n\nUntouched paragraph")
        XCTAssertEqual(editor.paneState?.lineEndingDisplayLabel, "BOM · CRLF")

        editor.returnToReader()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        XCTAssertFalse(editor.isEditing)

        XCTAssertEqual(try Data(contentsOf: fileURL), exactBytes)
        await assertDraftMissing(docID, in: store.editorDraftStore)
        XCTAssertFalse(editor.hasRecoverableDraft)
    }

    func testVaultLineSpacingCopyFindAndReload() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(".obsidian")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let library = LibraryRecord(displayName: "Vault", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        try writeUTF8("Meet\nat dusk.\n\nBring a battery.\n\n| h |\n|---|\n| a<br>b |", to: id.relativePath, in: root)
        let loaded = try await WorkspaceDocument.read(id, in: library).document
        let rendering = DocumentRendering()
        let layout = DocumentRendering.Layout(width: 440, theme: AppearancePreferences.default.snapshot(for: .light))
        rendering.render(loaded, layout: layout, wiki: nil, imagesChanged: { _ in }, isCurrent: { true }, ready: { _, _ in })
        await rendering.task?.value
        let rendered = try XCTUnwrap(rendering.current(for: loaded))
        let text = rendered.attributedString.string
        let first = (text as NSString).paragraphRange(for: NSRange(location: 0, length: 1))
        XCTAssertEqual((text as NSString).substring(with: first).trimmingCharacters(in: .newlines), "Meet\u{2028}at dusk.")
        XCTAssertEqual(ReaderFind(text: text, query: "Meet at", caseSensitive: true).matches(), [NSRange(location: 0, length: 7)])
        let view = NeonInkTextView()
        view.string = text
        view.setSelectedRange(NSRange(location: 0, length: text.utf16.count))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(view.writeSelection(to: board, type: .string))
        let copy = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(copy.contains("Meet\nat dusk."))
        XCTAssertTrue(copy.contains("a\nb"))
        XCTAssertFalse(copy.contains("\u{2028}"))
        try Data(#"{"strictLineBreaks":true}"#.utf8).write(to: folder.appendingPathComponent("app.json"))
        let reloaded = try await WorkspaceDocument.read(id, in: library).document
        XCTAssertEqual(loaded.contentRevision, reloaded.contentRevision)
        XCTAssertFalse(rendering.canKeep(layout, for: reloaded))
        XCTAssertNil(rendering.current(for: reloaded))
    }

    func testVaultPassageJumpAndReviewAnchor() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: false)
        let source = "%%\n# Wrong section\n%%\n# Correct\n\nFirst%%🪐%%<BR />second\n\n# Other\n\nFirst<br>second"
        let library = LibraryRecord(displayName: "Vault", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        try writeUTF8(source, to: id.relativePath, in: root)
        let loaded = try await WorkspaceDocument.read(id, in: library).document
        let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline,
                                                             snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 480)
        let passage = loaded.dialect.passage(in: source, atUTF16Offset: (source as NSString).range(of: "second").location)
        let target = PassageParagraphJumpTarget(sourceText: passage.text, sourceUTF16Offset: passage.offset)
        let match = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
        let visible = rendered.attributedString.string
        let range = (visible as NSString).range(of: "First\u{2028}second")
        XCTAssertEqual(match.utf16Range.location, range.location)
        guard case .captured(let anchor) = DocumentReviewAnchorEngine.captureUnambiguousAnchor(
            in: visible, range: range, surface: .renderedMarkdown, revision: loaded.contentRevision
        ) else { return XCTFail("Could not capture visible passage") }
        XCTAssertEqual(anchor.quote, "First\u{2028}second")
        XCTAssertTrue(DocumentReviewAnchorEngine.verifiesOriginalQuote(anchor, in: visible, revision: loaded.contentRevision))
        XCTAssertNil(ResearchCitation.target(in: source, visible: visible, selection: range))
    }

    func testVaultParagraphSavePreservesOtherBytes() async throws {
        for live in [true, false] {
            let workspace = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let root = workspace.appendingPathComponent("Vault")
            try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
            let library = LibraryRecord(displayName: "Vault", rootPath: root.path)
            let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
            let id = DocumentID(libraryID: library.id, relativePath: "Note.md")
            let original = """
            ---
            custom: { nested: [one, two] }
            ---
            %% résumé  \nmore %%
            > [!tip] Read  \n> carefully ^tip

            Change this paragraph.

            ```dataview
            TABLE file.name
            ```
            ```dataviewjs
            dv.list([])
            ```
            ```tasks
            not done
            ```
            <% tp.file.title %>  \nend ^id
            """.replacingOccurrences(of: "\n", with: "\r\n").replacingOccurrences(of: "%%\r\n>", with: "%%\n>") + (live ? "\r\n" : "")
            let url = try writeUTF8(original, to: id.relativePath, in: root)
            await openAndLoad(id, in: store)
            let editor = store.sourceEditor
            editor.selectMode(live ? .live : .source)
            let opened = await waitUntil { editor.isEditing && editor.paneState != nil }
            XCTAssertTrue(opened)
            XCTAssertTrue(editor.text.contains("%% résumé"))
            editor.text = editor.text.replacingOccurrences(of: "Change this", with: "Updated")
            editor.save()
            let saved = await editor.flushPendingDraft()
            XCTAssertTrue(saved)
            XCTAssertEqual(try Data(contentsOf: url), Data(original.replacingOccurrences(of: "Change this", with: "Updated").utf8))
            await flushDocumentWork(store)
        }
    }

    func testHumanSavePreservesBOMAndCRLFPreservesEditorOnReloadAndNeverSubmitsToInbox() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorHumanSave")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        var initialBytes = Data([0xEF, 0xBB, 0xBF])
        initialBytes.append(Data("# Rollout\r\n\r\nStep one.\r\nStep two.".utf8))
        let fileURL = try writeData(initialBytes, to: "rollout.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libraryRoot.path)
        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let docID = DocumentID(libraryID: library.id, relativePath: "rollout.md")
        let editor = store.sourceEditor
        _ = try await reconcileLibrary(library, into: store)

        await openAndLoad(docID, in: store)
        let originalRevision = store.currentDocumentRevision

        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing && editor.paneState != nil }
        XCTAssertTrue(opened)

        editor.text = "# Rollout\n\nStep one updated.\nStep two."
        XCTAssertEqual(editor.paneState?.saveState, .dirty)
        XCTAssertEqual(editor.paneState?.isStandardSaveEnabled, true)

        editor.save()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        guard case .saved = editor.paneState?.saveState else {
            return XCTFail("Expected saved state after human save")
        }

        // Exact BOM + CRLF + no trailing newline preserved on disk.
        var expectedBytes = Data([0xEF, 0xBB, 0xBF])
        expectedBytes.append(Data("# Rollout\r\n\r\nStep one updated.\r\nStep two.".utf8))
        XCTAssertEqual(try Data(contentsOf: fileURL), expectedBytes)

        // Reader reloaded after human save, editor remained open without reentrancy.
        await flushDocumentWork(store)
        XCTAssertNotNil(store.currentDocumentRevision)
        XCTAssertNotEqual(store.currentDocumentRevision, originalRevision)
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertNil(store.currentDocumentComparison)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, "# Rollout\n\nStep one updated.\nStep two.")

        // A human save must never submit a review, whether queued or already delivered.
        await store.humanSaveRescanTasks[library.id]?.value
        let savedRevision = DocumentRevisionHasher.sha256Hex(data: expectedBytes)
        let recorded = await waitUntil { await reviewStore.documentState(for: docID)?.currentRevision == savedRevision }
        XCTAssertTrue(recorded)
        let review = await reviewStore.documentState(for: docID)
        XCTAssertEqual(review?.status, .baseline)
        await store.refreshReviewInboxFromStore()
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        let pendingMCP = try store.mcpReviewQueue.pendingRequests()
        XCTAssertTrue(pendingMCP.isEmpty)
        await assertDraftMissing(docID, in: store.editorDraftStore)
    }

    func testHumanSaveReauthorizesAgainstPersistedLibraryState() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorFreshAuth")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalText = "# Spec\n\nInitial content.\n"
        let fileURL = try writeUTF8(originalText, to: "spec.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "SpecLib", rootPath: libraryRoot.path)
        let (store, persistence, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "spec.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        editor.text = "# Spec\n\nEdited after library removed from persisted state.\n"

        // Remove the library from persisted state.json before saving to verify fresh reauthorization.
        try persistence.save(
            AppStateSnapshot(
                libraries: [],
                selectedSidebar: .allLibraries,
                currentDocument: nil,
                appearance: .default
            )
        )

        editor.save()
        let flushed = await editor.flushPendingDraft()
        XCTAssertNotNil(editor.paneState?.saveState.failureMessage)

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), originalText)
        XCTAssertTrue(flushed)
        let persistedDraft = await store.editorDraftStore.loadDraft(for: docID)
        XCTAssertEqual(persistedDraft?.editedText, "# Spec\n\nEdited after library removed from persisted state.\n")
    }

    // MARK: - Durable Drafts, Switch/Quit Flushing & Pending Draft Recovery

    func testSwitchAndQuitFlushDraftsDurablyAndSurfaceRecoveryIndicatorOnReopen() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorDraftRecovery")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let docAOriginal = "# Doc A\n\nOriginal A.\n"
        let docAURL = try writeUTF8(docAOriginal, to: "a.md", in: libraryRoot)
        _ = try writeUTF8("# Doc B\n\nOriginal B.\n", to: "b.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let editor = store.sourceEditor

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing }
        XCTAssertTrue(openedA)

        editor.text = "# Doc A\n\nUnsaved edits before switch.\n"
        editor.selection = NeonInkCore.EditorSelection(location: 10, length: 7)
        XCTAssertTrue(editor.needsDraftFlush)

        // Switch away to Doc B: editor exits and flushes Doc A's draft without touching Doc A on disk.
        editor.documentWillChange()
        XCTAssertFalse(editor.isEditing)
        await openAndLoad(docB, in: store)
        let flushedSwitch = await editor.flushPendingDraft()
        XCTAssertTrue(flushedSwitch)
        XCTAssertEqual(try String(contentsOf: docAURL, encoding: .utf8), docAOriginal)
        XCTAssertFalse(editor.hasRecoverableDraft)

        // Return to Doc A in reader mode -> pending recoverable draft indicator surfaces automatically.
        editor.documentWillChange()
        await openAndLoad(docA, in: store)
        let indicated = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicated)
        XCTAssertFalse(editor.isEditing)

        // Enter editor -> draftRecovery banner is presented and explicit recovery restores text & selection.
        editor.beginEditing()
        let reopenedA = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopenedA)
        XCTAssertTrue(editor.hasRecoverableDraft)

        editor.paneActions.onRecoverDraft?()
        let recovered = await waitUntil {
            editor.text == "# Doc A\n\nUnsaved edits before switch.\n"
                && editor.paneState?.draftRecovery == nil
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(editor.selection, NeonInkCore.EditorSelection(location: 10, length: 7))

        editor.selectMode(.source)
        editor.text = "# Doc A\n\nUnsaved edits before quit.\n"
        XCTAssertTrue(editor.needsDraftFlush)
        let flushedQuit = await editor.flushPendingDraft()
        XCTAssertTrue(flushedQuit)
        XCTAssertFalse(editor.needsDraftFlush)
        let draftOnDisk = await store.editorDraftStore.loadDraft(for: docA)
        XCTAssertEqual(draftOnDisk?.editedText, "# Doc A\n\nUnsaved edits before quit.\n")
        store.saveImmediately()
        store.shutdownMonitoring()
        let reopened = AppStore(persistence: store.persistence, autoLaunchRestore: true)
        defer { reopened.shutdownMonitoring() }
        await reopened.restoreOnLaunchTask?.value
        await flushDocumentWork(reopened)
        await reopened.presentDefaultMarkdownMode()
        XCTAssertTrue(reopened.sourceEditor.hasRecoverableDraft)
        XCTAssertEqual(reopened.sourceEditor.mode, .read)
        reopened.saveImmediately()
        XCTAssertEqual(reopened.persistence.load().currentMarkdownMode, "source")
        reopened.sourceEditor.beginEditing()
        let resumed = await waitUntil { reopened.sourceEditor.mode == .source }
        XCTAssertTrue(resumed)
        XCTAssertNotNil(reopened.sourceEditor.paneState?.draftRecovery)
        XCTAssertEqual(try String(contentsOf: docAURL, encoding: .utf8), docAOriginal)
    }

    func testDiscardRecoverableDraftRemovesDraftWithoutTouchingDisk() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorDiscardDraft")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let diskText = "# Note\n\nOn disk.\n"
        let fileURL = try writeUTF8(diskText, to: "note.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "note.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)
        editor.text = "# Note\n\nTemporary draft.\n"
        editor.documentWillChange()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)

        await openAndLoad(docID, in: store)
        let indicated = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicated)
        editor.beginEditing()
        let reopened = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopened)

        editor.paneActions.onDiscardDraft?()
        let discarded = await waitUntil { !editor.hasRecoverableDraft && editor.paneState?.draftRecovery == nil }
        XCTAssertTrue(discarded)

        await assertDraftMissing(docID, in: store.editorDraftStore)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), diskText)
    }

    func testFailedDraftFlushKeepsEditorOpenWithoutLosingUnsavedEdits() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorFailedFlush")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Important\n\nOriginal.\n", to: "important.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "important.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        // Place a regular file where the Drafts directory must be so draft persistence fails closed.
        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsDirURL)

        let unsavedText = "# Important\n\nDo not lose these edits.\n"
        editor.text = unsavedText
        editor.returnToReader()

        let flushResult = await editor.flushPendingDraft()
        XCTAssertNotNil(editor.paneState?.statusMessage)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, unsavedText)
        XCTAssertFalse(flushResult)
        XCTAssertTrue(editor.needsDraftFlush)
    }

    // MARK: - Conflict Detection & Explicit Reviewed Choices

    private func editSeededPlan(
        root: URL, support: URL, file: StaticString = #filePath, line: UInt = #line
    ) async throws -> (library: LibraryRecord, store: AppStore, id: DocumentID, editor: AppEditorController) {
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let store = try makeStore(appSupportDir: support, libraries: [library]).store
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        await openAndLoad(id, in: store)
        store.sourceEditor.beginEditing()
        let opened = await waitUntil { store.sourceEditor.isEditing }
        XCTAssertTrue(opened, file: file, line: line)
        return (library, store, id, store.sourceEditor)
    }

    func testShowInReaderUsesTheComparedRevisionWithoutEditingOrDroppingTheDraft() async throws {
        let workspace = try makeTempDirectory(prefix: "ShowSavedChange")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let support = workspace.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let original = "# Plan\n\nA paragraph on disk.\n\nReview this saved change.\n"
        let url = try writeUTF8(original, to: "plan.md", in: root)
        let (_, store, id, editor) = try await editSeededPlan(root: root, support: support)
        let draft = original.replacingOccurrences(of: "on disk", with: "in a draft")
        editor.text = draft
        editor.selection = EditorSelection(location: (draft as NSString).range(of: "A paragraph").location)
        store.jumpFromChangesView(lineNumber: 5, utf16Offset: nil, comparedText: "A previous revision")
        // A mistaken return runs in a task, so let it settle before checking.
        await editor.flushPendingDraft()
        XCTAssertEqual(store.statusBanner?.message, "The saved file changed. Reopen the comparison to jump to this change.")
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, draft)

        let loaded = try XCTUnwrap(store.loadedDocument)
        let rendered = try XCTUnwrap(store.renderedDocument)
        let reader = makeSelectableReaderHarness(
            documentID: loaded.id, documentURL: loaded.fileURL, renderedDocument: rendered,
            sourceText: loaded.sourceText, sourceRevision: loaded.contentRevision, controller: store.passageSelection
        )
        defer { withExtendedLifetime(reader) {} }
        XCTAssertNil(store.passageSelection.lastNavigationResult)
        store.jumpFromChangesView(lineNumber: 5, utf16Offset: nil, comparedText: original)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        XCTAssertFalse(editor.isEditing)
        XCTAssertTrue(editor.hasRecoverableDraft)
        let saved = await store.editorDraftStore.loadDraft(for: id)
        XCTAssertEqual(saved?.editedText, draft)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
        // The draft caret sits in another paragraph.
        let jumped = await waitUntil { store.passageSelection.lastNavigationResult != nil }
        XCTAssertTrue(jumped)
        let result = try XCTUnwrap(store.passageSelection.lastNavigationResult)
        let landed = (rendered.attributedString.string as NSString).substring(with: result.resolvedRange)
        XCTAssertTrue(landed.contains("Review this saved change."), landed)
    }

    func testReturningToReaderUsesCurrentDraftBaseAfterConflictAndDiscard() async throws {
        let workspace = try makeTempDirectory(prefix: "ReaderDraftBase")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let support = workspace.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        _ = try writeUTF8("Original", to: "plan.md", in: root)
        _ = try writeUTF8("Other", to: "other.md", in: root)
        let (library, store, id, editor) = try await editSeededPlan(root: root, support: support)
        editor.text = "First draft"
        _ = try writeUTF8("External change", to: "plan.md", in: root)
        store.reloadCurrentDocumentPreservingAnchor(for: id)
        await flushDocumentWork(store)
        let conflicted = await waitUntil { editor.paneState?.conflict != nil }
        XCTAssertTrue(conflicted)
        // Undo to the original text still needs recovery against the newer disk version.
        editor.text = "Original"
        XCTAssertFalse(editor.session.hasUnsavedChanges)
        XCTAssertTrue(editor.session.hasActiveConflict)
        editor.returnToReader()
        let returned = await waitUntil { !editor.isEditing && editor.hasRecoverableDraft }
        XCTAssertTrue(returned)
        XCTAssertTrue(editor.draftAndDiskDiverged)

        await openAndLoad(.init(libraryID: library.id, relativePath: "other.md"), in: store)
        await openAndLoad(id, in: store)
        await editor.waitForDraftProbe()
        XCTAssertTrue(editor.draftAndDiskDiverged)
        editor.beginEditing()
        let reopened = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopened)
        editor.paneActions.onDiscardDraft?()
        let discarded = await waitUntil { editor.paneState?.draftRecovery == nil }
        XCTAssertTrue(discarded)
        editor.text = "Replacement draft"
        editor.returnToReader()
        let replaced = await waitUntil { !editor.isEditing && editor.hasRecoverableDraft }
        XCTAssertTrue(replaced)
        XCTAssertFalse(editor.draftAndDiskDiverged)
    }

    func testRecoveryOpensDiffInOneStepAndLeavesBothVersionsIntact() async throws {
        let workspace = try makeTempDirectory(prefix: "CompareDraft")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let support = workspace.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let url = try writeUTF8("# Plan\n\nInitial.\n", to: "plan.md", in: root)
        _ = try writeUTF8("# Another\n", to: "another.md", in: root)
        let (library, store, id, editor) = try await editSeededPlan(root: root, support: support)
        let draft = "# Plan\n\nDraft only 🎒.\n"
        editor.text = draft
        editor.documentWillChange()
        await openAndLoad(.init(libraryID: library.id, relativePath: "another.md"), in: store)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        let disk = "# Plan\n\nDisk version.\n"
        _ = try writeUTF8(disk, to: "plan.md", in: root)
        await openAndLoad(id, in: store)
        await editor.waitForDraftProbe()
        XCTAssertTrue(editor.draftAndDiskDiverged)
        editor.beginEditing(recoverForComparison: true)
        let compared = await waitUntil { editor.paneState?.conflict != nil }
        XCTAssertTrue(compared)
        XCTAssertEqual(editor.text, draft)
        XCTAssertEqual(editor.paneState?.conflict?.diskText, disk)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), disk)
        editor.returnToReader()
        let closed = await waitUntil { !editor.isEditing && editor.hasRecoverableDraft }
        XCTAssertTrue(closed)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), disk)

        let renamed = DocumentID(libraryID: library.id, relativePath: "renamed.md")
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent(renamed.relativePath))
        store.currentDocumentID = renamed
        store.loadedDocument = try DocumentLoader.load(documentID: renamed, in: library)
        let relocated = await editor.reconcileExternalRenames([id: renamed], forLibraryID: library.id)
        XCTAssertTrue(relocated)
        XCTAssertTrue(editor.draftAndDiskDiverged)
    }

    private func assertAttachmentRefused(_ store: AppStore, file: StaticString = #filePath, line: UInt = #line) {
        let editor = store.sourceEditor
        let undo = EditorUndoController()
        undo.lastDocumentID = editor.paneState?.documentID
        undo.lastUndoResetRevision = editor.session.undoResetRevision
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.attachments = .editor(editor, undo: undo)
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(Data([1]), forType: .png)
        XCTAssertFalse(editor.canInsertAttachment, file: file, line: line)
        view.paste(from: board)
        XCTAssertEqual(store.statusBanner?.message, "Check that the note is open for editing and try again.", file: file, line: line)
    }

    func testExternalEditConflictRequiresExplicitReviewAndSupportsBothChoices() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorConflict")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let fileURL = try writeUTF8("# Plan\n\nBase line.\n", to: "plan.md", in: libraryRoot)
        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        editor.text = "# Plan\n\nHuman draft edit.\n"

        _ = try writeUTF8("# Plan\n\nAgent revision on disk.\n", to: "plan.md", in: libraryRoot)
        editor.libraryDidChange(library.id)

        let conflicted = await waitUntil {
            editor.paneState?.saveState == .conflict && editor.paneState?.conflict != nil
        }
        assertAttachmentRefused(store)
        XCTAssertTrue(conflicted)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.conflict?.diskText, "# Plan\n\nAgent revision on disk.\n")
        XCTAssertEqual(editor.paneState?.isStandardSaveEnabled, false)

        // Standard save must refuse to overwrite an active conflict.
        editor.save()
        let refusalSettled = await editor.flushPendingDraft()
        XCTAssertTrue(refusalSettled)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "# Plan\n\nAgent revision on disk.\n")
        XCTAssertEqual(editor.text, "# Plan\n\nHuman draft edit.\n")
        XCTAssertNotNil(editor.paneState?.conflict)

        // Choice 1: Explicit Save Reviewed Draft commits merged content against the compared disk revision.
        editor.text = "# Plan\n\nMerged human + agent revision.\n"
        editor.paneActions.onSaveAfterConflictReview?()
        let savedMergedFlushed = await editor.flushPendingDraft()
        XCTAssertTrue(savedMergedFlushed)
        guard case .saved = editor.paneState?.saveState else {
            return XCTFail("Expected saved state after conflict review save")
        }
        XCTAssertNil(editor.paneState?.conflict)
        XCTAssertEqual(
            try String(contentsOf: fileURL, encoding: .utf8),
            "# Plan\n\nMerged human + agent revision.\n"
        )

        // Choice 2: Trigger another conflict and explicitly choose Use Disk Version.
        editor.text = "# Plan\n\nSecond local draft.\n"
        _ = try writeUTF8("# Plan\n\nNewer disk revision.\n", to: "plan.md", in: libraryRoot)
        editor.libraryDidChange(library.id)
        let secondConflict = await waitUntil { editor.paneState?.conflict != nil }
        XCTAssertTrue(secondConflict)

        editor.paneActions.onUseDiskVersion?()
        let usedDisk = await waitUntil {
            editor.paneState?.conflict == nil && editor.text == "# Plan\n\nNewer disk revision.\n"
        }
        XCTAssertTrue(usedDisk)
        XCTAssertEqual(editor.paneState?.saveState, .clean)
        await assertDraftMissing(docID, in: store.editorDraftStore)
    }

    // MARK: - External Rename & Exclusion Handling

    func testExternalRenameAndExclusionWhileEditingPreserveDraftSafely() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorRenameExclude")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let oldURL = try writeUTF8("# Draft\n\nBefore rename.\n", to: "docs/old.md", in: libraryRoot)
        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let oldID = DocumentID(libraryID: library.id, relativePath: "docs/old.md")
        let newID = DocumentID(libraryID: library.id, relativePath: "docs/renamed.md")
        let editor = store.sourceEditor

        await openAndLoad(oldID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)
        editor.text = "# Draft\n\nUnsaved edits across rename.\n"

        // Simulate reconciled rename on disk and in AppStore.
        let newURL = libraryRoot.appendingPathComponent("docs/renamed.md")
        try FileManager.default.moveItem(at: oldURL, to: newURL)
        store.currentDocumentID = newID
        editor.libraryDidChange(library.id)

        assertAttachmentRefused(store)
        let renamed = await waitUntil { editor.paneState?.relativePath == "docs/renamed.md" }
        XCTAssertTrue(renamed)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, "# Draft\n\nUnsaved edits across rename.\n")

        // Now exclude "docs" in library settings: editor must close while preserving the unsaved draft.
        XCTAssertTrue(store.updateLibraryExclusions(id: library.id, exclusions: ["docs"]))

        XCTAssertFalse(editor.isEditing)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        let preservedDraft = await store.editorDraftStore.loadDraft(for: newID)
        XCTAssertEqual(preservedDraft?.editedText, "# Draft\n\nUnsaved edits across rename.\n")
    }

    // MARK: - Return to Reader Jump Matching Doc & Revision

    func testReturnToReaderSchedulesJumpToRenderedParagraphMatchingDocAndRevision() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorReturnJump")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let initialMarkdown = """
        # Migration Plan

        Introductory context paragraph before the deployment steps.

        ## Rollback

        Original rollback instructions stay here for comparison.
        """
        _ = try writeUTF8(initialMarkdown, to: "migration.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "migration.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        let initialLoaded = try XCTUnwrap(store.loadedDocument)
        let initialParsed = try XCTUnwrap(initialLoaded.parsedDocument)
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let initialRendered = await MarkdownDocumentRenderer.render(
            document: initialParsed,
            outline: initialLoaded.outline,
            snapshot: theme,
            contentWidth: 680
        )

        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        let editedMarkdown = """
        # Migration Plan

        Introductory context paragraph before the deployment steps.

        ## Rollback

        Execute the verified blue-green rollback checklist immediately if canary telemetry degrades.
        """
        editor.text = editedMarkdown
        editor.save()
        let savedFlushed = await editor.flushPendingDraft()
        XCTAssertTrue(savedFlushed)
        guard case .saved = editor.paneState?.saveState else {
            return XCTFail("Expected saved state after editor save")
        }

        // Attach a rendered reader with the STALE pre-save revision before returning to reader:
        // the scheduled jump must NOT fire on the stale revision.
        let reader = makeSelectableReaderHarness(
            documentID: initialLoaded.id,
            documentURL: initialLoaded.fileURL,
            renderedDocument: initialRendered,
            sourceText: initialLoaded.sourceText,
            sourceRevision: initialLoaded.contentRevision,
            themeSnapshot: theme,
            controller: store.passageSelection
        )
        defer { withExtendedLifetime(reader) {} }

        let targetNeedle = "verified blue-green rollback checklist"
        let utf16Offset = (editedMarkdown as NSString).range(of: targetNeedle).location
        XCTAssertNotEqual(utf16Offset, NSNotFound)

        editor.paneActions.onReturnToReader(utf16Offset)
        let returnedFlushed = await editor.flushPendingDraft()
        XCTAssertTrue(returnedFlushed)
        XCTAssertFalse(editor.isEditing)
        await Task.yield()
        await Task.yield()
        XCTAssertNil(store.passageSelection.lastNavigationResult)

        // Now apply the matching post-save rendered document & revision: scheduled jump fires accurately.
        let reloadedDoc = try DocumentLoader.load(documentID: docID, in: library)
        let reloadedParsed = try XCTUnwrap(reloadedDoc.parsedDocument)
        let reloadedRendered = await MarkdownDocumentRenderer.render(
            document: reloadedParsed,
            outline: reloadedDoc.outline,
            snapshot: theme,
            contentWidth: 680
        )

        reader.coordinator.applyViewUpdate(makeSelectableReaderView(
            documentID: reloadedDoc.id,
            documentURL: reloadedDoc.fileURL,
            renderedDocument: reloadedRendered,
            sourceText: reloadedDoc.sourceText,
            sourceRevision: reloadedDoc.contentRevision,
            themeSnapshot: theme,
            controller: store.passageSelection
        ))

        let jumped = await waitUntil { store.passageSelection.lastNavigationResult != nil }
        XCTAssertTrue(jumped)
        let navResult = try XCTUnwrap(store.passageSelection.lastNavigationResult)
        let landed = (reloadedRendered.attributedString.string as NSString).substring(with: navResult.resolvedRange)
        XCTAssertTrue(landed.contains("verified blue-green rollback checklist"))
    }

    // MARK: - Reentrancy & Stale Callback Bleed

    func testRapidSwitchDuringBeginEditingPreventsStaleCallbackBleed() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorStaleSwitch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha.\n", to: "a.md", in: libraryRoot)
        _ = try writeUTF8("# Doc B\n\nBeta.\n", to: "b.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let editor = store.sourceEditor

        await openAndLoad(docA, in: store)

        // Start opening Doc A, double-trigger beginEditing, then immediately switch to Doc B.
        XCTAssertEqual(store.loadedDocument?.id, docA)
        editor.beginEditing()
        XCTAssertTrue(editor.isOpening)
        editor.beginEditing()
        editor.documentWillChange()
        await openAndLoad(docB, in: store)

        await editor.settlePendingWork(forLibraryID: library.id)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)

        XCTAssertFalse(editor.isEditing)
        XCTAssertNil(editor.paneState)
        XCTAssertEqual(store.currentDocumentID, docB)
    }
}
