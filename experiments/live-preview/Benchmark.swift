import AppKit
import QuartzCore

/// Force layout and an offscreen draw for every operation, including the plain control.
@MainActor
func benchmark(_ args: [String]) throws {
    let check = args[0] == "--check"
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 780, height: 700),
                        styleMask: .borderless, backing: .buffered, defer: false)
    panel.appearance = NSAppearance(named: .aqua)
    let start = CACurrentMediaTime()
    let source = check ? sample : try String(contentsOfFile: args[2], encoding: .utf8)
    let editor = Editor(panel, source: source, preview: check || args[1] == "live",
                        document: check ? sampleURL : URL(fileURLWithPath: args[2]))
    let view = editor.view
    let scroll = editor.scroll
    scroll.layoutSubtreeIfNeeded()
    let bitmap = view.bitmapImageRepForCachingDisplay(in: view.visibleRect)!
    func draw() {
        scroll.layoutSubtreeIfNeeded()
        view.textLayoutManager!.textViewportLayoutController.layoutViewport()
        view.cacheDisplay(in: view.visibleRect, to: bitmap)
    }
    draw()
    let first = (CACurrentMediaTime() - start) * 1000
    func hasInk() -> Bool {
        autoreleasepool {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) {
                    if let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                       pixel.alphaComponent > 0.8, pixel.redComponent < 0.65 { return true }
                }
            }
            return false
        }
    }
    func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
    func checkResult(_ value: Bool, _ message: String = "Unexpected preview or source", line: Int = #line) {
        if !value { fail("Check failed at Benchmark.swift:\(line). \(message)") }
    }
    guard hasInk() else { fail("Blank first viewport. Use a nonempty fixture.") }
    func measure(_ action: () -> Void) -> Double {
        autoreleasepool {
            let begin = CACurrentMediaTime()
            action()
            draw()
            return (CACurrentMediaTime() - begin) * 1000
        }
    }
    func waitForMedia() {
        let deadline = Date().addingTimeInterval(15)
        while editor.live.isLoadingMedia && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            draw()
        }
        guard !editor.live.isLoadingMedia else { fail("Preview render timed out.") }
    }
    if check {
        func pixels() -> Data {
            draw()
            return bitmap.representation(using: .png, properties: [:])!
        }
        func displayedLine(at offset: Int) -> String {
            let content = view.textContentStorage!
            let location = content.location(content.documentRange.location, offsetBy: offset)!
            let fragment = view.textLayoutManager!.textLayoutFragment(for: location)!
            return (fragment.textElement as! NSTextParagraph).attributedString.string
        }
        waitForMedia()
        let ready = (CACurrentMediaTime() - start) * 1000
        let title = pixels()
        let caret = (source as NSString).range(of: "six").location
        checkResult(!displayedLine(at: caret).contains("**") && displayedLine(at: 0).hasPrefix("#"),
                    "Selection \(view.selectedRange()), title \(displayedLine(at: 0)), body \(displayedLine(at: caret))")
        view.setSelectedRange(NSRange(location: caret, length: 0))
        let prose = pixels()
        checkResult(title != prose, "Stale paragraph after caret move")
        checkResult(displayedLine(at: caret).contains("**six**") && !displayedLine(at: 0).hasPrefix("#"))
        editor.setPreview(false)
        checkResult(pixels() != prose)
        editor.setPreview(true)
        // Returning from Source revalidates local images asynchronously.
        // Compare the completed view with the original, including its pixels.
        draw()
        waitForMedia()
        let restored = pixels()
        checkResult(restored == prose && view.selectedRange().location == caret && displayedLine(at: caret).contains("**six**"))
        view.insertText("🌊 ", replacementRange: view.selectedRange())
        checkResult(view.string.contains("**🌊 six**") && pixels() != prose)
        view.undoManager!.undo()
        draw()
        checkResult(view.string == source && displayedLine(at: caret).contains("**six**") && pixels() == prose)
        let photo = (source as NSString).range(of: "![").location
        let diagram = (source as NSString).range(of: "```mermaid").location
        let checkBox = (source as NSString).range(of: "- [ ]").location
        func click(_ offset: Int) {
            let rect = editor.live.glyphRect(at: offset)!
            let point = NSPoint(x: offset == checkBox ? rect.midX : view.visibleRect.midX, y: rect.midY)
            let handled = editor.live.handleClick(at: point)
            checkResult(handled)
            draw()
        }
        checkResult(displayedLine(at: photo).hasPrefix("\u{fffc}"))
        checkResult(displayedLine(at: diagram).hasPrefix("\u{fffc}"))
        click(checkBox)
        checkResult(view.string.contains("- [x] Pack"))
        view.undoManager!.undo()
        draw()
        checkResult(view.string == source && displayedLine(at: checkBox).hasPrefix("☐"))
        click(checkBox)
        click(checkBox)
        checkResult(view.string == source)
        click(photo)
        checkResult(displayedLine(at: photo).hasPrefix("!["))
        click(diagram)
        checkResult(displayedLine(at: diagram).hasPrefix("```mermaid"))
        view.setSelectedRange(NSRange(location: caret, length: 0))
        draw()
        checkResult(displayedLine(at: diagram).hasPrefix("\u{fffc}"))
        let wideHeight = editor.live.glyphRect(at: photo)!.height
        panel.setContentSize(NSSize(width: 510, height: 700))
        draw()
        checkResult(editor.live.glyphRect(at: photo)!.height < wideHeight && editor.live.glyphRect(at: checkBox)!.minY < 600)
        panel.setContentSize(NSSize(width: 780, height: 700))
        draw()
        // Include the photo and the cached diagram in every timed redraw.
        var edits: [Double] = []
        for _ in 0..<60 {
            edits.append(measure { view.insertText("x", replacementRange: view.selectedRange()) })
            edits.append(measure { view.deleteBackward(nil) })
        }
        checkResult(view.string == source && editor.live.diagramRenderCount == 1)
        checkResult(displayedLine(at: photo).hasPrefix("\u{fffc}") && displayedLine(at: diagram).hasPrefix("\u{fffc}"))
        click(diagram)
        let stop = (source as NSString).range(of: "Waterfalls")
        view.setSelectedRange(stop)
        view.insertText("Twin falls lookout", replacementRange: stop)
        let changed = CACurrentMediaTime()
        view.setSelectedRange(NSRange(location: caret, length: 0))
        draw()
        waitForMedia()
        let update = (CACurrentMediaTime() - changed) * 1000
        checkResult(editor.live.diagramRenderCount == 2 && displayedLine(at: diagram).hasPrefix("\u{fffc}"))
        checkResult(pixels() != prose)
        view.undoManager!.undo()
        draw()
        checkResult(view.string == source)
        let table = (source as NSString).range(of: "| Lens").location
        // Undo queues its table refresh on the main actor. Run the work queued before this call once,
        // without retrying until the pixels match.
        func finishQueuedRefresh() {
            var finished = false
            Task { finished = true }
            let deadline = Date().addingTimeInterval(5)
            while !finished && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.001))
            }
            checkResult(finished, "Queued refresh timed out")
        }
        // Draw only the table, so a diagram that finishes later can't affect the comparison.
        // The attachment looks identical in storage with stale cells.
        func drawnTable() -> (frame: NSRect, pixels: Data) {
            view.setSelectedRange(NSRange(location: 0, length: 0))
            draw()
            waitForMedia()
            view.scrollRangeToVisible(NSRange(location: table, length: 1))
            draw()
            checkResult(displayedLine(at: table).hasPrefix("\u{fffc}"), "No table preview")
            let frame = editor.live.glyphRect(at: table)!
            checkResult(frame.width > 400 && view.visibleRect.contains(frame), "The table is off screen")
            let image = view.bitmapImageRepForCachingDisplay(in: frame)!
            view.cacheDisplay(in: frame, to: image)
            return (frame, image.representation(using: .png, properties: [:])!)
        }
        finishQueuedRefresh()
        let originalTable = drawnTable()
        let tableRect = originalTable.frame
        checkResult(drawnTable() == originalTable, "The table changed without an edit")
        checkResult(editor.live.handleClick(at: NSPoint(x: tableRect.maxX - 20, y: tableRect.midY)))
        draw()
        let iso = (source as NSString).range(of: "1600")
        checkResult(view.selectedRange().location == iso.location && displayedLine(at: table).hasPrefix("| Lens"))
        checkResult(displayedLine(at: (source as NSString).range(of: "2000").location).hasPrefix("| 35"))
        view.insertText("3200", replacementRange: iso)
        checkResult(view.string == (source as NSString).replacingCharacters(in: iso, with: "3200"))
        let editedTable = drawnTable()
        checkResult(editedTable.frame == originalTable.frame, "Editing one cell moved the table")
        checkResult(editedTable.pixels != originalTable.pixels, "Table still shows the old cell")
        view.undoManager!.undo()
        draw()
        checkResult(view.string == source)
        finishQueuedRefresh()
        checkResult(drawnTable() == originalTable, "Undo left a stale table")
        print(String(format: "Aurora sample (ms)  first prose %.2f  both previews %.2f  edit p95 %.2f  changed diagram %.2f",
                     first, ready, p95(edits), update))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        view.selectAll(nil)
        draw()
        checkResult(view.writeSelection(to: pasteboard, types: view.writablePasteboardTypes))
        checkResult(pasteboard.string(forType: .string) == source, "Display characters leaked into copied Markdown")
        view.setSelectedRange(NSRange(location: view.textStorage!.length, length: 0))
        draw()
        checkResult(displayedLine(at: view.textStorage!.length - 1).contains("**Source**"))
        view.insertText("\n**more**", replacementRange: view.selectedRange())
        draw()
        checkResult(displayedLine(at: view.selectedRange().location - 1).hasPrefix("**more**"))
        view.insertText("\n- [] test", replacementRange: view.selectedRange())
        draw()
        let compact = view.textStorage!.length - "- [] test".utf16.count
        checkResult(displayedLine(at: compact).hasPrefix("☐"))
        let marker = editor.live.glyphRect(at: compact)!
        checkResult(editor.live.handleClick(at: NSPoint(x: marker.midX, y: marker.midY)))
        checkResult(view.string.hasSuffix("- [x] test"))
        checkResult(view.selectedRange().location == compact + "- [x] ".utf16.count)
        print("Passed reveal, source, undo, copy, Unicode, image, diagram, table, resize and task checks")
        return
    }

    let clip = scroll.contentView
    var typing = [Double](), moving = [Double](), scrolling = [Double]()
    func checkCaret() {
        let content = view.textContentStorage!
        guard let visible = view.textLayoutManager!.textViewportLayoutController.viewportRange else {
            fail("No visible text at the benchmark position.")
        }
        let start = content.offset(from: content.documentRange.location, to: visible.location)
        let end = content.offset(from: content.documentRange.location, to: visible.endLocation)
        guard (start..<end).contains(view.selectedRange().location), hasInk() else {
            fail("Missed the target viewport. Try a longer fixture.")
        }
    }
    for fraction in [0.0, 0.50, 0.85] {
        let text = view.textStorage!.mutableString
        let offset = Int(Double(text.length) * fraction)
        let nearby = NSRange(location: offset, length: min(1024, text.length - offset))
        let bold = text.range(of: " **", options: .literal, range: nearby)
        let anchor = bold.location == NSNotFound
            ? text.paragraphRange(for: NSRange(location: offset, length: 0)).location
            : NSMaxRange(bold)
        view.setSelectedRange(NSRange(location: anchor, length: 0))
        view.scrollRangeToVisible(view.selectedRange())
        draw()
        waitForMedia()
        checkCaret()
        for _ in 0..<10 {
            let before = clip.bounds.minY
            let target = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: 240))
            guard target.minY >= before + 239 else { fail("Insufficient scroll space. Use a longer fixture.") }
            scrolling.append(measure {
                clip.scroll(to: target.origin)
                scroll.reflectScrolledClipView(clip)
            })
            guard clip.bounds.minY > before, hasInk() else { fail("Stationary or blank scroll.") }
        }
        view.scrollRangeToVisible(view.selectedRange())
        draw()
        for _ in 0..<20 {
            let before = view.selectedRange()
            moving.append(measure { view.moveDown(nil) })
            guard view.selectedRange() != before else { fail("Reached the end. Use a longer fixture.") }
        }
        checkCaret()
        // Anchor both modes at the same source position even if line wrapping differs.
        view.setSelectedRange(NSRange(location: anchor, length: 0))
        view.scrollRangeToVisible(view.selectedRange())
        draw()
        for _ in 0..<20 {
            typing.append(measure { view.insertText("x", replacementRange: view.selectedRange()) })
        }
        checkResult(view.selectedRange().location == anchor + 20)
        checkCaret()
        for _ in 0..<20 {
            typing.append(measure { view.deleteBackward(nil) })
        }
        checkResult(view.selectedRange().location == anchor)
        checkCaret()
    }
    checkResult(view.string == source)
    func p95(_ samples: [Double]) -> Double {
        samples.sorted()[Int(ceil(0.95 * Double(samples.count))) - 1]
    }
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    checkResult(result == KERN_SUCCESS)
    let report = [
        "open": first, "edit": p95(typing), "move": p95(moving), "scroll": p95(scrolling),
        "firstMax": typing[0], "laterMax": typing.dropFirst().max()!,
        "peakMiB": Double(info.ledger_phys_footprint_peak) / 1048576
    ]
    print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self))
}

/// Include deferred TextKit invalidations. A synchronous loop can miss the
/// expensive redraw one run-loop turn after a caption edit.
@MainActor
func benchmarkTableCaptions() async {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600),
                        styleMask: .borderless, backing: .buffered, defer: false)
    for rows in [250, 1000, 5000] {
        let table = "| Name | Value | Note |\n|---|---:|---|\n"
            + (1...rows).map { "| Row \($0) | \($0 * 7) | some **note** text here |\n" }.joined()
        for gap in ["", "\n"] {
            let source = "Top\n\n" + table + gap + "Caption line\n\nEnd\n"
            let editor = Editor(panel, source: source, preview: true)
            let view = editor.view
            let caret = NSMaxRange((source as NSString).range(of: "Caption line"))
            view.setSelectedRange(NSRange(location: caret, length: 0))
            view.scrollRangeToVisible(view.selectedRange())
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            view.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
            // Raw Markdown would also type quickly, so require the drawn table and a visible caption.
            func checkPreview() {
                let content = view.textContentStorage!
                let start = content.location(content.documentRange.location, offsetBy: "Top\n\n".utf16.count)!
                let line = view.textLayoutManager?.textLayoutFragment(for: start)?.textElement as? NSTextParagraph
                precondition(line?.attributedString.string.hasPrefix("\u{fffc}") == true, "No table preview")
                let typed = editor.live.glyphRect(at: view.selectedRange().location - 1)
                precondition(typed.map(view.visibleRect.intersects) == true, "The caption is off screen")
            }
            checkPreview()
            var samples: [Double] = []
            for _ in 0..<15 {
                let start = CACurrentMediaTime()
                view.insertText("x", replacementRange: view.selectedRange())
                await Task.yield()
                await Task.yield()
                view.textLayoutManager?.textViewportLayoutController.layoutViewport()
                view.displayIfNeeded()
                samples.append((CACurrentMediaTime() - start) * 1000)
            }
            checkPreview()
            precondition(view.string.contains("Caption line" + String(repeating: "x", count: samples.count)))
            let label = gap.isEmpty ? "adjacent" : "blank line"
            print("\(rows) rows, \(label), median \(String(format: "%.2f", samples.sorted()[samples.count / 2])) ms")
            editor.live.detach()
        }
    }
}
