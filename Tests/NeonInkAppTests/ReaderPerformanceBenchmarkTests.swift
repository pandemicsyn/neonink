import AppKit
import Darwin
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import QuartzCore
import WebKit
import XCTest

/// Invoked by script/bench in a fresh release XCTest process per sample.
/// Use the real reader and a private cache. Only the separate, opt-in
/// display test orders a window on screen.
@MainActor
final class ReaderPerformanceBenchmarkTests: XCTestCase {
    private let theme = AppearancePreferences.default.snapshot(for: .light)
    private let viewport = NSRect(x: 0, y: 0, width: 780, height: 700)
    private let stepPoints: CGFloat = 240

    func testDisplayIntervalMedian() {
        let split = Array(repeating: 20.0, count: 30) + Array(repeating: 10.0, count: 30)
        XCTAssertEqual(ReaderDisplayProbe.summary(split, budget: 1000 / 60)["median_ms"], 15)
        XCTAssertEqual(ReaderDisplayProbe.summary([20, 10, 12], budget: 16)["median_ms"], 12)
    }

    private struct Scroll: Encodable {
        let stepPoints: CGFloat
        let stepTimesMs: [Double]
    }

    private struct Cache: Encodable {
        let coldRenderMs, memoryHitMs, diskHitMs: Double
        let coldMisses, memoryHits, diskHits: Int
        let diskCacheEntries, diskCacheBytes: Int
    }

    private struct Sample: Encodable {
        let schemaVersion = 2
        let workload: String
        let documentRevision: String
        let documentBytes: Int64
        let chars, headings: Int
        let loadMs, renderMs, layoutDisplayMs, firstReadableMs: Double
        let displayedNativePixels: Bool
        let backingScale: CGFloat
        let viewportPoints: [CGFloat]
        var memoryMib: [String: Double]
        var documentPath: String?
        var scroll: Scroll?
        var documentPaths: [String]?
        var rendererVersion: String?
        var diagrams, totalDiagramBlocks: Int?
        var cache: Cache?
    }

    func testSyntheticTwoMiBReaderBenchmark() async throws {
        let root = try workspace()
        let heading = "End of synthetic 2 MiB document"
        let line = "Sensor calibration 21.5°C: steady baseline readings verified."
        let paragraph = String(repeating: line + "  ", count: 31) + line + "\n\n"
        let header = "# Synthetic Boundary Document!\n\n"
        let tail = "\n# \(heading)\n"
        let bytes = 2_097_152 - header.utf8.count - tail.utf8.count
        let (count, remainder) = bytes.quotientAndRemainder(dividingBy: paragraph.utf8.count)
        let text = header + String(repeating: paragraph, count: count)
            + String(repeating: "a", count: max(0, remainder - 1)) + (remainder > 0 ? "\n" : "") + tail
        try Data(text.utf8).write(to: root.appendingPathComponent("exact-2mib.md"))
        try await measure("synthetic_2mib", root: root, path: "exact-2mib.md", lastHeading: heading)
    }

    func testMermaidCacheLifecycleBenchmark() async throws {
        let root = try workspace()
        let markdown = """
        # Survey schedule

        The first station opens at dawn. Record the water level before setting out.

        ~~~mermaid
        flowchart LR
            Harbor --> Gauge --> Log
        ~~~

        ## Evening check

        ~~~mermaid
        sequenceDiagram
            Crew->>Station: Request reading
            Station-->>Crew: Current water level
        ~~~
        """
        try Data(markdown.utf8).write(to: root.appendingPathComponent("DiagramPlan.md"))
        try await measure("mermaid_cache", root: root, path: "DiagramPlan.md")
    }

    func testCorpusTwoMiBReaderBenchmark() async throws {
        try await measure("corpus_2mib", root: harbor(), path: "archive/2097152.md", lastHeading: "End of survey 2097152")
    }

    func testCorpusMermaidCacheBenchmark() async throws {
        try await measure("corpus_mermaid", root: harbor(), path: "survey/Guide.md")
    }

    func testLiveDisplayCadence() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["NEONINK_RUN_LIVE_DISPLAY"] == "1", env["CI"] == nil,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              let screen = NSScreen.main, screen.maximumFramesPerSecond > 0 else {
            throw XCTSkip("Requires explicit opt-in on an unlocked Mac with a display.")
        }
        try await measure("live_display", root: harbor(), path: "archive/2097152.md", screen: screen)
    }

    private func harbor() throws -> URL {
        guard ProcessInfo.processInfo.environment["NEONINK_RUN_BENCHMARKS"] == "1",
              let path = ProcessInfo.processInfo.environment["NEONINK_CORPUS_DIR"], !path.isEmpty else {
            throw XCTSkip("Run script/bench --corpus to measure the generated corpus.")
        }
        return URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("Harbor")
    }

    private func workspace() throws -> URL {
        guard ProcessInfo.processInfo.environment["NEONINK_RUN_BENCHMARKS"] == "1" else {
            throw XCTSkip("Run script/bench for release performance measurements.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NeonInkBench-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    private func measure(
        _ workload: String, root: URL, path: String, lastHeading: String? = nil, screen: NSScreen? = nil
    ) async throws {
        _ = NSApplication.shared
        let library = LibraryRecord(displayName: "Reader benchmark", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: path)
        let cacheDirectory = try workspace()
        let initial = try footprint()
        let start = CACurrentMediaTime()
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let parsed = try XCTUnwrap(loaded.parsedDocument)
        let didLoad = CACurrentMediaTime()
        let rendered = await MarkdownDocumentRenderer.render(
            document: parsed, outline: loaded.outline, snapshot: theme, contentWidth: theme.typography.layoutWidth
        )
        let didRender = CACurrentMediaTime()

        // Keep the synchronous first paint ahead of any queued Mermaid work.
        let reader = SelectableReaderView(
            documentID: loaded.id, documentURL: loaded.fileURL, renderedDocument: rendered,
            sourceText: loaded.sourceText, sourceRevision: loaded.contentRevision, documentFormat: loaded.format,
            isSourceMode: false, themeSnapshot: theme, findMatches: [], activeFindMatchIndex: 0,
            findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0,
            mermaidSnapshotService: MermaidSnapshotService(cacheDirectoryURL: cacheDirectory),
            onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in }
        )
        let coordinator = reader.makeCoordinator()
        let scroll = coordinator.makeScrollView()
        let window = NSPanel(
            contentRect: viewport,
            styleMask: screen == nil ? .borderless : [.nonactivatingPanel, .titled],
            backing: .buffered, defer: false
        )
        if let screen {
            window.setContentSize(NSSize(
                width: max(1, min(1280, floor(screen.visibleFrame.width - 64))),
                height: max(1, min(960, floor(screen.visibleFrame.height - 100)))
            ))
            window.setFrame(
                ReaderDisplayProbe.centeredFrame(size: window.frame.size, in: screen.visibleFrame),
                display: false
            )
        }
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        defer {
            SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator)
            window.close()
        }
        window.contentView = scroll
        coordinator.applyViewUpdate(reader)
        scroll.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        let rect = text.visibleRect
        XCTAssertGreaterThan(rect.height, 0)
        let bitmap = try XCTUnwrap(text.bitmapImageRepForCachingDisplay(in: rect))
        text.cacheDisplay(in: rect, to: bitmap)
        let didDraw = CACurrentMediaTime()
        let first = try footprint()
        coordinator.detachMermaidController()
        // Do not count an allocated but blank bitmap as readable.
        let painted = containsInk(bitmap)
        XCTAssertTrue(painted, "The first viewport is blank.")
        if let screen {
            let probe = ReaderDisplayProbe(
                scrollView: scroll, coordinator: coordinator,
                length: rendered.attributedString.length, screen: screen,
                documentRevision: loaded.contentRevision
            )
            try await probe.run(in: window)
            return
        }
        var sample = Sample(
            workload: workload, documentRevision: loaded.contentRevision,
            documentBytes: loaded.fileSizeBytes, chars: rendered.attributedString.length,
            headings: rendered.headings.count, loadMs: (didLoad - start) * 1000, renderMs: (didRender - didLoad) * 1000,
            layoutDisplayMs: (didDraw - didRender) * 1000, firstReadableMs: (didDraw - start) * 1000,
            displayedNativePixels: painted, backingScale: window.backingScaleFactor,
            viewportPoints: [rect.width, rect.height],
            memoryMib: ["baseline_footprint": initial.current, "after_first_readable_footprint": first.current]
        )
        let final: (current: Double, peak: Double, resident: Double)
        if let lastHeading {
            XCTAssertEqual(loaded.fileSizeBytes, 2_097_152)
            XCTAssertEqual(rendered.headings.last?.outline.title, lastHeading)
            sample.documentPath = path
            sample.scroll = try measureScroll(text, bitmap: bitmap)
            final = try footprint()
        } else {
            sample.documentPaths = [path]
            final = try await measureCache(rendered.mermaidDiagrams, in: cacheDirectory, sample: &sample)
        }
        let key = lastHeading == nil ? "after_disk_reopen_footprint" : "after_scroll_footprint"
        sample.memoryMib[key] = final.current
        sample.memoryMib["peak_footprint"] = final.peak
        sample.memoryMib["delta_footprint"] = max(0, final.current - initial.current)
        sample.memoryMib["resident"] = final.resident
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        print("[NeonInkBench] " + (try String(decoding: encoder.encode(sample), as: UTF8.self)))
    }

    private func containsInk(_ bitmap: NSBitmapImageRep) -> Bool {
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.alphaComponent > 0.8, color.redComponent < 0.65 {
                    return true
                }
            }
        }
        return false
    }

    /// Ten steps at each of three positions. Seeking to the region is separate
    /// from the timed steady scrolling and must actually move the viewport.
    private func measureScroll(_ text: NSTextView, bitmap: NSBitmapImageRep) throws -> Scroll {
        let clip = try XCTUnwrap(text.enclosingScrollView?.contentView)
        let layout = try XCTUnwrap(text.layoutManager)
        let container = try XCTUnwrap(text.textContainer)
        var durations: [Double] = []
        for fraction in [0.0, 0.50, 0.85] {
            let offset = Int(Double(text.string.utf16.count) * fraction)
            text.scrollRangeToVisible(NSRange(location: offset, length: 1))
            let area = text.visibleRect.offsetBy(dx: -text.textContainerOrigin.x, dy: -text.textContainerOrigin.y)
            let glyphs = layout.glyphRange(forBoundingRect: area, in: container)
            guard NSLocationInRange(offset, layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)) else {
                XCTFail("The seek to \(Int(fraction * 100))% stopped before its text.")
                throw CancellationError()
            }
            for _ in 0..<10 {
                let before = clip.bounds.minY
                let start = CACurrentMediaTime()
                clip.scroll(to: CGPoint(x: 0, y: before + stepPoints))
                text.enclosingScrollView?.reflectScrolledClipView(clip)
                let rect = text.visibleRect
                layout.ensureLayout(forBoundingRect: rect, in: container)
                text.cacheDisplay(in: rect, to: bitmap)
                durations.append((CACurrentMediaTime() - start) * 1000)
                XCTAssertGreaterThan(clip.bounds.minY, before, "A stationary viewport invalidates the measurement.")
            }
        }
        return Scroll(stepPoints: stepPoints, stepTimesMs: durations)
    }

    private func footprint() throws -> (current: Double, peak: Double, resident: Double) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
        let mib = 1_048_576.0
        return (Double(info.phys_footprint) / mib,
                max(Double(info.ledger_phys_footprint_peak), Double(info.phys_footprint)) / mib,
                Double(info.resident_size) / mib)
    }

    private func measureCache(
        _ diagrams: [RenderedMermaidDiagram], in root: URL, sample: inout Sample
    ) async throws -> (current: Double, peak: Double, resident: Double) {
        func service(_ name: String) throws -> MermaidSnapshotService {
            let rules = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: rules, withIntermediateDirectories: false)
            let store = try XCTUnwrap(WKContentRuleListStore(url: rules))
            let renderer = MermaidWebViewSnapshotRenderer(ruleCompiler: HTMLIsolation.makeContentRuleCompiler { store })
            return MermaidSnapshotService(renderer: renderer, cacheDirectoryURL: root)
        }
        let cold = try service("cold-rules")
        var seen: Set<MermaidCacheKey> = []
        let requests = diagrams.map {
            MermaidSnapshotRequest(source: $0.source, theme: MermaidThemeStyle(snapshot: theme), targetWidth: 680, scale: 2)
        }.filter { seen.insert(cold.cacheKey(for: $0)).inserted }
        XCTAssertFalse(requests.isEmpty)
        sample.rendererVersion = cold.rendererVersion
        sample.totalDiagramBlocks = diagrams.count
        sample.diagrams = requests.count
        func run(_ service: MermaidSnapshotService, expectHit: Bool) async throws -> (ms: Double, digests: [String]) {
            var images: [Data] = []
            let start = CACurrentMediaTime()
            for request in requests {
                guard case .snapshot(let snapshot, let hit) = await service.snapshot(for: request),
                      hit == expectHit, !snapshot.pngData.isEmpty else {
                    await service.invalidate()
                    throw NSError(domain: "ReaderBenchmark", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "Expected a real Mermaid cache \(expectHit ? "hit" : "miss")."
                    ])
                }
                images.append(snapshot.pngData)
            }
            // Keep only the hashes between phases. Exclude hashing from the measured time.
            let elapsed = (CACurrentMediaTime() - start) * 1000
            return (elapsed, images.map { DocumentRevisionHasher.sha256Hex(data: $0) })
        }
        let first = try await run(cold, expectHit: false)
        sample.memoryMib["after_cold_render_footprint"] = try footprint().current
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "mermaid" }
        let bytes = try files.reduce(0) { try $0 + XCTUnwrap($1.resourceValues(forKeys: [.fileSizeKey]).fileSize) }
        XCTAssertEqual(files.count, requests.count)
        XCTAssertTrue(requests.allSatisfy { cold.cachedSnapshot(for: $0) != nil })
        let memory = try await run(cold, expectHit: true)
        await cold.invalidate()
        let fresh = try service("warm-rules")
        XCTAssertTrue(requests.allSatisfy { fresh.cachedSnapshot(for: $0) == nil })
        let disk = try await run(fresh, expectHit: true)
        let afterReopen = try footprint()
        await fresh.invalidate()
        XCTAssertEqual(first.digests, memory.digests)
        XCTAssertEqual(first.digests, disk.digests)
        sample.cache = Cache(
            coldRenderMs: first.ms, memoryHitMs: memory.ms, diskHitMs: disk.ms,
            coldMisses: first.digests.count, memoryHits: memory.digests.count, diskHits: disk.digests.count,
            diskCacheEntries: files.count, diskCacheBytes: bytes
        )
        return afterReopen
    }
}
