import AppKit
import Darwin
import Foundation
import MarkdownKit
@testable import NeonInkCore
import WebKit
import XCTest

enum ReaderBenchmarkHarness {
    static let defaultFrameBudgetMs = 16.67
    static let budget60HzMs = 16.67
    static let budget120HzMs = 8.33
    static let viewportSize = NSSize(width: 780, height: 700)
    static let contentWidth: CGFloat = 720
    static let defaultScrollStepPoints: CGFloat = 240
    static let defaultStepsPerRegion = 10
    static let benchLinePrefix = "[NeonInkBench] "

    struct MemorySnapshot: Sendable {
        let physicalFootprintBytes: UInt64
        let peakPhysicalFootprintBytes: UInt64
        let residentBytes: UInt64

        var physicalFootprintMiB: Double {
            ReaderBenchmarkHarness.bytesToMiB(physicalFootprintBytes)
        }

        var peakPhysicalFootprintMiB: Double {
            ReaderBenchmarkHarness.bytesToMiB(peakPhysicalFootprintBytes)
        }

        var residentMiB: Double {
            ReaderBenchmarkHarness.bytesToMiB(residentBytes)
        }
    }

    struct ScrollSummary: Encodable, Sendable {
        let stepCount: Int
        let stepPoints: Double
        let stepTimesMs: [Double]
        let stepMedianMs: Double
        let stepP95Ms: Double
        let stepMaxMs: Double
        let frameBudgetMs: Double
        let hitchCount: Int
        let hitchRatePct: Double
        let overBudgetMs: Double
        let hitchCount60Hz: Int
        let hitchRate60HzPct: Double
        let overBudget60HzMs: Double
        let hitchCount120Hz: Int
        let hitchRate120HzPct: Double
        let overBudget120HzMs: Double

        enum CodingKeys: String, CodingKey {
            case stepCount = "step_count"
            case stepPoints = "step_points"
            case stepTimesMs = "step_times_ms"
            case stepMedianMs = "step_median_ms"
            case stepP95Ms = "step_p95_ms"
            case stepMaxMs = "step_max_ms"
            case frameBudgetMs = "frame_budget_ms"
            case hitchCount = "hitch_count"
            case hitchRatePct = "hitch_rate_pct"
            case overBudgetMs = "over_budget_ms"
            case hitchCount60Hz = "hitch_count_60hz"
            case hitchRate60HzPct = "hitch_rate_60hz_pct"
            case overBudget60HzMs = "over_budget_60hz_ms"
            case hitchCount120Hz = "hitch_count_120hz"
            case hitchRate120HzPct = "hitch_rate_120hz_pct"
            case overBudget120HzMs = "over_budget_120hz_ms"
        }
    }

    struct DocumentMemoryReport: Encodable, Sendable {
        let baselineFootprint: Double
        let afterFirstReadableFootprint: Double
        let afterScrollFootprint: Double
        let peakFootprint: Double
        let deltaFootprint: Double
        let resident: Double

        enum CodingKeys: String, CodingKey {
            case baselineFootprint = "baseline_footprint"
            case afterFirstReadableFootprint = "after_first_readable_footprint"
            case afterScrollFootprint = "after_scroll_footprint"
            case peakFootprint = "peak_footprint"
            case deltaFootprint = "delta_footprint"
            case resident
        }
    }

    struct MermaidMemoryReport: Encodable, Sendable {
        let baselineFootprint: Double
        let afterFirstReadableFootprint: Double
        let afterColdRenderFootprint: Double
        let afterDiskReopenFootprint: Double
        let peakFootprint: Double
        let deltaFootprint: Double
        let resident: Double

        enum CodingKeys: String, CodingKey {
            case baselineFootprint = "baseline_footprint"
            case afterFirstReadableFootprint = "after_first_readable_footprint"
            case afterColdRenderFootprint = "after_cold_render_footprint"
            case afterDiskReopenFootprint = "after_disk_reopen_footprint"
            case peakFootprint = "peak_footprint"
            case deltaFootprint = "delta_footprint"
            case resident
        }
    }

    struct DocumentBenchmarkPayload: Encodable, Sendable {
        let schemaVersion: Int
        let workload: String
        let documentPath: String
        let documentBytes: Int64
        let chars: Int
        let headings: Int
        let loadMs: Double
        let renderMs: Double
        let layoutDisplayMs: Double
        let firstReadableMs: Double
        let displayedNativePixels: Bool
        let scroll: ScrollSummary
        let memoryMiB: DocumentMemoryReport

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case workload
            case documentPath = "document_path"
            case documentBytes = "document_bytes"
            case chars
            case headings
            case loadMs = "load_ms"
            case renderMs = "render_ms"
            case layoutDisplayMs = "layout_display_ms"
            case firstReadableMs = "first_readable_ms"
            case displayedNativePixels = "displayed_native_pixels"
            case scroll
            case memoryMiB = "memory_mib"
        }
    }

    struct MermaidCacheSummary: Encodable, Sendable {
        let coldRenderMs: Double
        let coldMisses: Int
        let memoryHitMs: Double
        let memoryHits: Int
        let diskHitMs: Double
        let diskHits: Int
        let diskCacheEntries: Int
        let diskCacheBytes: Int

        enum CodingKeys: String, CodingKey {
            case coldRenderMs = "cold_render_ms"
            case coldMisses = "cold_misses"
            case memoryHitMs = "memory_hit_ms"
            case memoryHits = "memory_hits"
            case diskHitMs = "disk_hit_ms"
            case diskHits = "disk_hits"
            case diskCacheEntries = "disk_cache_entries"
            case diskCacheBytes = "disk_cache_bytes"
        }
    }

    struct MermaidBenchmarkPayload: Encodable, Sendable {
        let schemaVersion: Int
        let workload: String
        let documentPaths: [String]
        let diagrams: Int
        let totalDiagramBlocks: Int
        let rendererVersion: String
        let loadMs: Double
        let renderMs: Double
        let layoutDisplayMs: Double
        let firstReadableMs: Double
        let displayedNativePixels: Bool
        let cache: MermaidCacheSummary
        let memoryMiB: MermaidMemoryReport

        enum CodingKeys: String, CodingKey {
            case schemaVersion = "schema_version"
            case workload
            case documentPaths = "document_paths"
            case diagrams
            case totalDiagramBlocks = "total_diagram_blocks"
            case rendererVersion = "renderer_version"
            case loadMs = "load_ms"
            case renderMs = "render_ms"
            case layoutDisplayMs = "layout_display_ms"
            case firstReadableMs = "first_readable_ms"
            case displayedNativePixels = "displayed_native_pixels"
            case cache
            case memoryMiB = "memory_mib"
        }
    }

    /// Offscreen native AppKit reader viewport used to exercise real NSTextStorage,
    /// NSLayoutManager, NSTextView layout, and synchronous cacheDisplay(in:to:) draw callbacks
    /// without activating NSApp or ordering a visible window on screen.
    @MainActor
    final class NativeViewport {
        let window: NSWindow
        let scrollView: NSScrollView
        let textStorage: NSTextStorage
        let layoutManager: NSLayoutManager
        let textContainer: NSTextContainer
        let textView: NSTextView
        private var isTornDown = false

        init(themeSnapshot: ResolvedThemeSnapshot) {
            _ = NSApplication.shared

            let viewportSize = ReaderBenchmarkHarness.viewportSize
            let frame = NSRect(origin: .zero, size: viewportSize)
            let offscreenOrigin = NSPoint(x: -16_384, y: -16_384)
            let window = NSWindow(
                contentRect: NSRect(origin: offscreenOrigin, size: viewportSize),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(
                named: themeSnapshot.theme.appearance == .dark ? .darkAqua : .aqua
            )

            let scrollView = NSScrollView(frame: frame)
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.drawsBackground = true
            scrollView.backgroundColor = themeSnapshot.colors.readerBackground.nsColor

            let textStorage = NSTextStorage()
            let layoutManager = NSLayoutManager()
            textStorage.addLayoutManager(layoutManager)

            let textContainer = NSTextContainer(
                size: NSSize(width: ReaderBenchmarkHarness.contentWidth, height: CGFloat.greatestFiniteMagnitude)
            )
            textContainer.widthTracksTextView = true
            textContainer.lineFragmentPadding = 0
            layoutManager.addTextContainer(textContainer)

            let textView = NSTextView(frame: frame, textContainer: textContainer)
            textView.isEditable = false
            textView.isSelectable = true
            textView.isRichText = true
            textView.isHorizontallyResizable = false
            textView.isVerticallyResizable = true
            textView.minSize = NSSize(width: 0, height: viewportSize.height)
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.autoresizingMask = [.width]
            textView.drawsBackground = true
            textView.backgroundColor = themeSnapshot.colors.readerBackground.nsColor
            textView.textContainerInset = NSSize(width: 30, height: 28)

            scrollView.documentView = textView
            window.contentView = scrollView
            scrollView.layoutSubtreeIfNeeded()

            self.window = window
            self.scrollView = scrollView
            self.textStorage = textStorage
            self.layoutManager = layoutManager
            self.textContainer = textContainer
            self.textView = textView
        }

        func attachAndDisplayFirstViewport(attributedString: NSAttributedString) -> (displayMs: Double, displayedNativePixels: Bool) {
            let start = CFAbsoluteTimeGetCurrent()
            // Match SelectableReaderView: continuous layout for ordinary notes, non-contiguous for large files.
            layoutManager.allowsNonContiguousLayout = attributedString.length > 131_072
            textStorage.setAttributedString(attributedString)
            scrollView.layoutSubtreeIfNeeded()

            let visibleRect = clampedVisibleRect()
            layoutManager.ensureLayout(forBoundingRect: visibleRect, in: textContainer)
            let displayed = renderVisibleRect(visibleRect, reusing: nil)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            return (elapsedMs, displayed)
        }

        func measureScroll(
            frameBudgetMs: Double = ReaderBenchmarkHarness.defaultFrameBudgetMs,
            stepPoints: CGFloat = ReaderBenchmarkHarness.defaultScrollStepPoints,
            stepsPerRegion: Int = ReaderBenchmarkHarness.defaultStepsPerRegion
        ) -> ScrollSummary {
            let viewportRect = clampedVisibleRect()
            let reusableRep = makeBitmapRep(for: viewportRect)
            var stepTimesMs: [Double] = []
            stepTimesMs.reserveCapacity(stepsPerRegion * 3)

            let totalChars = textStorage.length
            let regionFractions: [Double] = totalChars > 4_000 ? [0.0, 0.50, 0.85] : [0.0]
            let stepsInSingleRegion = totalChars > 4_000 ? stepsPerRegion : stepsPerRegion * 3

            for fraction in regionFractions {
                var currentY = seekUnmeasured(toCharacterFraction: fraction, viewportRect: viewportRect)
                var direction: CGFloat = 1.0
                for _ in 0..<stepsInSingleRegion {
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let proposedY = max(0, currentY + stepPoints * direction)
                    let targetRect = NSRect(
                        x: 0,
                        y: proposedY,
                        width: viewportRect.width,
                        height: viewportRect.height
                    )
                    layoutManager.ensureLayout(forBoundingRect: targetRect, in: textContainer)

                    let maxY = max(0, textView.frame.height - scrollView.contentView.bounds.height)
                    let clampedY: CGFloat
                    if maxY > 0 {
                        if proposedY >= maxY {
                            clampedY = maxY
                            direction = -1.0
                        } else if proposedY <= 0 {
                            clampedY = 0
                            direction = 1.0
                        } else {
                            clampedY = proposedY
                        }
                    } else {
                        clampedY = 0
                    }

                    scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    let activeRect = clampedVisibleRect()
                    layoutManager.ensureLayout(forBoundingRect: activeRect, in: textContainer)
                    _ = renderVisibleRect(activeRect, reusing: reusableRep)
                    let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    stepTimesMs.append(dtMs)
                    currentY = clampedY
                }
            }

            return ReaderBenchmarkHarness.summarizeScrollSteps(
                stepTimesMs,
                stepPoints: Double(stepPoints),
                frameBudgetMs: frameBudgetMs
            )
        }

        func teardown() {
            guard !isTornDown else { return }
            isTornDown = true
            textStorage.setAttributedString(NSAttributedString())
            window.contentView = nil
            window.close()
        }

        private func seekUnmeasured(toCharacterFraction fraction: Double, viewportRect: NSRect) -> CGFloat {
            let maxChar = max(0, textStorage.length - 1)
            let targetY: CGFloat
            if fraction <= 0 || maxChar == 0 {
                targetY = 0
            } else {
                let targetChar = min(maxChar, max(0, Int(Double(maxChar) * fraction)))
                let charRange = NSRange(location: targetChar, length: 1)
                let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
                let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                let maxY = max(0, textView.frame.height - scrollView.contentView.bounds.height)
                targetY = min(max(0, rect.origin.y), maxY)
            }
            let seekRect = NSRect(x: 0, y: targetY, width: viewportRect.width, height: viewportRect.height)
            layoutManager.ensureLayout(forBoundingRect: seekRect, in: textContainer)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            return targetY
        }

        private func clampedVisibleRect() -> NSRect {
            let clipBounds = scrollView.contentView.bounds
            let rect = textView.visibleRect
            if rect.width > 0, rect.height > 0 {
                return rect
            }
            return NSRect(
                x: 0,
                y: max(0, clipBounds.origin.y),
                width: max(1, clipBounds.width > 0 ? clipBounds.width : ReaderBenchmarkHarness.viewportSize.width),
                height: max(1, clipBounds.height > 0 ? clipBounds.height : ReaderBenchmarkHarness.viewportSize.height)
            )
        }

        private func makeBitmapRep(for rect: NSRect) -> NSBitmapImageRep? {
            if let rep = textView.bitmapImageRepForCachingDisplay(in: rect) {
                return rep
            }
            let width = max(1, Int(rect.width.rounded(.up)))
            let height = max(1, Int(rect.height.rounded(.up)))
            return NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        }

        private func renderVisibleRect(_ rect: NSRect, reusing existingRep: NSBitmapImageRep?) -> Bool {
            let rep: NSBitmapImageRep?
            if let existingRep,
               Int(existingRep.size.width.rounded()) == Int(rect.width.rounded()),
               Int(existingRep.size.height.rounded()) == Int(rect.height.rounded()) {
                rep = existingRep
            } else {
                rep = makeBitmapRep(for: rect)
            }
            guard let bitmapRep = rep else {
                textView.displayIfNeeded()
                return false
            }
            textView.cacheDisplay(in: rect, to: bitmapRep)
            return bitmapRep.pixelsWide > 0 && bitmapRep.pixelsHigh > 0
        }
    }

    static func currentMemorySnapshot() -> MemorySnapshot {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPointer, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return MemorySnapshot(physicalFootprintBytes: 0, peakPhysicalFootprintBytes: 0, residentBytes: 0)
        }
        let currentFootprint = UInt64(info.phys_footprint)
        let ledgerPeak = info.ledger_phys_footprint_peak > 0 ? UInt64(info.ledger_phys_footprint_peak) : 0
        return MemorySnapshot(
            physicalFootprintBytes: currentFootprint,
            peakPhysicalFootprintBytes: max(currentFootprint, ledgerPeak),
            residentBytes: UInt64(info.resident_size)
        )
    }

    static func summarizeScrollSteps(
        _ rawStepsMs: [Double],
        stepPoints: Double,
        frameBudgetMs: Double
    ) -> ScrollSummary {
        let steps = rawStepsMs.isEmpty ? [0.0] : rawStepsMs
        let sorted = steps.sorted()
        let count = sorted.count
        let medianMs = median(ofSorted: sorted)
        let p95Ms = percentile(ofSorted: sorted, p: 0.95)
        let maxMs = sorted[count - 1]

        let primary = hitchStats(steps: steps, budgetMs: frameBudgetMs)
        let hz60 = hitchStats(steps: steps, budgetMs: budget60HzMs)
        let hz120 = hitchStats(steps: steps, budgetMs: budget120HzMs)

        return ScrollSummary(
            stepCount: count,
            stepPoints: round2(stepPoints),
            stepTimesMs: steps.map(round2),
            stepMedianMs: round2(medianMs),
            stepP95Ms: round2(p95Ms),
            stepMaxMs: round2(maxMs),
            frameBudgetMs: round2(frameBudgetMs),
            hitchCount: primary.count,
            hitchRatePct: round2(primary.ratePct),
            overBudgetMs: round2(primary.overBudgetMs),
            hitchCount60Hz: hz60.count,
            hitchRate60HzPct: round2(hz60.ratePct),
            overBudget60HzMs: round2(hz60.overBudgetMs),
            hitchCount120Hz: hz120.count,
            hitchRate120HzPct: round2(hz120.ratePct),
            overBudget120HzMs: round2(hz120.overBudgetMs)
        )
    }

    static func bytesToMiB(_ bytes: UInt64) -> Double {
        round2(Double(bytes) / (1024.0 * 1024.0))
    }

    static func round2(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    static func emit<T: Encodable>(_ payload: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        guard let json = String(data: data, encoding: .utf8) else {
            throw NSError(domain: "ReaderBenchmarkHarness", code: 1)
        }
        print("\(benchLinePrefix)\(json)")
    }

    private static func median(ofSorted sorted: [Double]) -> Double {
        let n = sorted.count
        guard n > 0 else { return 0 }
        if n % 2 == 1 {
            return sorted[n / 2]
        }
        return (sorted[n / 2 - 1] + sorted[n / 2]) / 2.0
    }

    private static func percentile(ofSorted sorted: [Double], p: Double) -> Double {
        let n = sorted.count
        guard n > 0 else { return 0 }
        let rank = Int(ceil(Double(n) * p)) - 1
        return sorted[min(n - 1, max(0, rank))]
    }

    private static func hitchStats(steps: [Double], budgetMs: Double) -> (count: Int, ratePct: Double, overBudgetMs: Double) {
        let budget = max(0.01, budgetMs)
        var hitches = 0
        var overBudget = 0.0
        for step in steps where step > budget {
            hitches += 1
            overBudget += step - budget
        }
        let rate = Double(hitches) / Double(max(1, steps.count)) * 100.0
        return (hitches, rate, overBudget)
    }
}

/// Opt-in release-to-release performance benchmark tests for Neon Ink.
/// Skipped automatically during normal `swift test` and `script/verify` runs unless
/// `NEONINK_RUN_BENCHMARKS=1` is set (and `NEONINK_CORPUS_DIR` for corpus workloads).
final class ReaderPerformanceBenchmarkTests: XCTestCase {
    private static let schemaVersion = 2
    private static let maxCorpusMermaidDiagrams = 6

    private func requireBenchmarkOptIn() throws {
        let raw = ProcessInfo.processInfo.environment["NEONINK_RUN_BENCHMARKS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard raw == "1" || raw == "true" || raw == "yes" else {
            throw XCTSkip("Set NEONINK_RUN_BENCHMARKS=1 to run opt-in reader performance benchmarks.")
        }
    }

    private func requireCorpusRootURL() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["NEONINK_CORPUS_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty else {
            throw XCTSkip("Set NEONINK_CORPUS_DIR to run external corpus performance benchmarks.")
        }
        let url = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("NEONINK_CORPUS_DIR does not exist: \(url.path)")
            throw XCTSkip("Corpus path unavailable")
        }
        return url
    }

    private func configuredFrameBudgetMs() -> Double {
        if let raw = ProcessInfo.processInfo.environment["NEONINK_BENCH_FRAME_BUDGET_MS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Double(raw),
           parsed.isFinite,
           parsed > 0 {
            return parsed
        }
        return ReaderBenchmarkHarness.defaultFrameBudgetMs
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    /// Writes a temporary exact-size Markdown file with multi-byte UTF-8 characters and a final sentinel heading.
    private func writeTemporaryTwoMiBMarkdown(at fileURL: URL, finalHeading: String) throws {
        let exactByteCount = 2_097_152
        let header = Data("# Synthetic Reader Benchmark!\n\n".utf8)
        let tail = Data("\n# \(finalHeading)\n".utf8)
        var bodySentence = Data("Sensor calibration 21.5°C: steady baseline readings verified.  ".utf8)
        while bodySentence.count < 64 {
            bodySentence.append(0x20)
        }
        let endSentence = Data("Sensor calibration 21.5°C: steady baseline readings verified.\n\n".utf8)
        XCTAssertEqual(bodySentence.count, 64)
        XCTAssertEqual(endSentence.count, 64)

        var paragraph = Data(capacity: 2_048)
        for _ in 0..<31 {
            paragraph.append(bodySentence)
        }
        paragraph.append(endSentence)

        var output = Data(capacity: exactByteCount)
        output.append(header)
        let budget = exactByteCount - header.count - tail.count
        let fullChunks = budget / paragraph.count
        for _ in 0..<fullChunks {
            output.append(paragraph)
        }
        let remainder = budget - fullChunks * paragraph.count
        if remainder == 1 {
            output.append(0x0A)
        } else if remainder > 1 {
            output.append(Data(repeating: 0x61, count: remainder - 1))
            output.append(0x0A)
        }
        output.append(tail)
        XCTAssertEqual(output.count, exactByteCount)

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try output.write(to: fileURL, options: .atomic)
    }

    private func writeTemporaryMermaidDocument(at fileURL: URL) throws {
        let markdown = """
        # Release Pipeline Benchmark Note

        This temporary synthetic document exercises prose-first layout followed by real Mermaid snapshot caching.

        | Stage | Responsibility | Persistence |
        | --- | --- | --- |
        | Load | Read bounded UTF-8 Markdown | Read-only library |
        | Render | Build attributed text and placeholders | In-memory |
        | Mermaid | Render isolated SVG snapshots | Private disk cache |

        ```swift
        struct BenchmarkStage {
            let name: String
            let keepsLibraryReadOnly = true
        }
        ```

        ## Pipeline Overview

        ```mermaid
        flowchart LR
            Disk[Markdown File] --> Parse[Bounded Parser]
            Parse --> Prose[Prose & Placeholders]
            Prose --> Viewport[Native Text Display]
            Prose -.-> WebKit[Isolated Mermaid Renderer]
            WebKit --> Memory[Memory LRU Cache]
            WebKit --> PrivateDisk[Private Disk Cache]
        ```

        ## Review Reopen Sequence

        ```mermaid
        sequenceDiagram
            participant Reader
            participant Service as MermaidSnapshotService
            participant Disk as PrivateDiskCache
            participant Renderer as WebViewRenderer
            Reader->>Service: Request diagram snapshot
            Service->>Disk: Check checksummed .mermaid entry
            alt Cold miss
                Service->>Renderer: Render isolated diagram
                Renderer-->>Service: PNG snapshot
                Service->>Disk: Atomic 0600 write
            else Warm reopen
                Disk-->>Service: Verified PNG snapshot
            end
            Service-->>Reader: Display snapshot without scroll jump
        ```

        Trailing verification sentence confirming post-diagram text stays readable immediately.
        """
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(markdown.utf8).write(to: fileURL, options: .atomic)
    }

    @MainActor
    private func measureDocumentWorkload(
        workload: String,
        library: LibraryRecord,
        relativePath: String,
        expectedFinalHeading: String
    ) async throws {
        let snapshot = AppearancePreferences.default.snapshot(for: .light)
        let frameBudgetMs = configuredFrameBudgetMs()
        let baselineMem = ReaderBenchmarkHarness.currentMemorySnapshot()

        let docID = DocumentID(libraryID: library.id, relativePath: relativePath)
        let loadStart = CFAbsoluteTimeGetCurrent()
        let loaded = try DocumentLoader.load(documentID: docID, in: library)
        let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0

        XCTAssertTrue(loaded.canRenderRichMarkdown)
        XCTAssertNil(loaded.fallbackReason)
        let ast = try XCTUnwrap(loaded.parsedDocument)

        let renderStart = CFAbsoluteTimeGetCurrent()
        let rendered = await MarkdownDocumentRenderer.render(
            document: ast,
            outline: loaded.outline,
            snapshot: snapshot,
            contentWidth: ReaderBenchmarkHarness.contentWidth
        )
        let renderMs = (CFAbsoluteTimeGetCurrent() - renderStart) * 1000.0

        XCTAssertTrue(rendered.attributedString.string.contains(expectedFinalHeading))
        XCTAssertEqual(rendered.headings.last?.outline.title, expectedFinalHeading)

        let viewport = ReaderBenchmarkHarness.NativeViewport(themeSnapshot: snapshot)
        defer { viewport.teardown() }

        let (layoutDisplayMs, displayedNativePixels) = viewport.attachAndDisplayFirstViewport(
            attributedString: rendered.attributedString
        )
        let firstReadableMem = ReaderBenchmarkHarness.currentMemorySnapshot()

        let scroll = viewport.measureScroll(frameBudgetMs: frameBudgetMs)
        let afterScrollMem = ReaderBenchmarkHarness.currentMemorySnapshot()

        let peakBytes = max(
            baselineMem.peakPhysicalFootprintBytes,
            firstReadableMem.peakPhysicalFootprintBytes,
            afterScrollMem.peakPhysicalFootprintBytes,
            baselineMem.physicalFootprintBytes,
            firstReadableMem.physicalFootprintBytes,
            afterScrollMem.physicalFootprintBytes
        )
        let deltaBytes = afterScrollMem.physicalFootprintBytes > baselineMem.physicalFootprintBytes
            ? afterScrollMem.physicalFootprintBytes - baselineMem.physicalFootprintBytes
            : 0

        let payload = ReaderBenchmarkHarness.DocumentBenchmarkPayload(
            schemaVersion: Self.schemaVersion,
            workload: workload,
            documentPath: relativePath,
            documentBytes: loaded.fileSizeBytes,
            chars: rendered.attributedString.length,
            headings: rendered.headings.count,
            loadMs: ReaderBenchmarkHarness.round2(loadMs),
            renderMs: ReaderBenchmarkHarness.round2(renderMs),
            layoutDisplayMs: ReaderBenchmarkHarness.round2(layoutDisplayMs),
            firstReadableMs: ReaderBenchmarkHarness.round2(loadMs + renderMs + layoutDisplayMs),
            displayedNativePixels: displayedNativePixels,
            scroll: scroll,
            memoryMiB: ReaderBenchmarkHarness.DocumentMemoryReport(
                baselineFootprint: baselineMem.physicalFootprintMiB,
                afterFirstReadableFootprint: firstReadableMem.physicalFootprintMiB,
                afterScrollFootprint: afterScrollMem.physicalFootprintMiB,
                peakFootprint: ReaderBenchmarkHarness.bytesToMiB(peakBytes),
                deltaFootprint: ReaderBenchmarkHarness.bytesToMiB(deltaBytes),
                resident: afterScrollMem.residentMiB
            )
        )
        try ReaderBenchmarkHarness.emit(payload)
    }

    @MainActor
    private func measureMermaidCacheWorkload(
        workload: String,
        library: LibraryRecord,
        primaryRelativePath: String,
        additionalRelativePaths: [String]
    ) async throws {
        let resources = try XCTUnwrap(
            MermaidBundledResources.locate(),
            "Pinned MarkdownKit Mermaid bundle must be discoverable for Mermaid cache benchmarks."
        )
        let tempRoot = try makeTempDirectory(prefix: "NeonInkBenchMermaid")
        let cacheDir = tempRoot.appendingPathComponent("MermaidCache", isDirectory: true)
        let ruleStore1Dir = tempRoot.appendingPathComponent("RuleStore1", isDirectory: true)
        let ruleStore2Dir = tempRoot.appendingPathComponent("RuleStore2", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStore1Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ruleStore2Dir, withIntermediateDirectories: true)

        let snapshot = AppearancePreferences.default.snapshot(for: .light)
        let themeStyle = MermaidThemeStyle(snapshot: snapshot)
        let baselineMem = ReaderBenchmarkHarness.currentMemorySnapshot()

        // 1. Prose-first open & native viewport display BEFORE any Mermaid WebKit work begins.
        let primaryID = DocumentID(libraryID: library.id, relativePath: primaryRelativePath)
        let loadStart = CFAbsoluteTimeGetCurrent()
        let primaryLoaded = try DocumentLoader.load(documentID: primaryID, in: library)
        let loadMs = (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0
        let primaryAST = try XCTUnwrap(primaryLoaded.parsedDocument)

        let renderStart = CFAbsoluteTimeGetCurrent()
        let primaryRendered = await MarkdownDocumentRenderer.render(
            document: primaryAST,
            outline: primaryLoaded.outline,
            snapshot: snapshot,
            contentWidth: ReaderBenchmarkHarness.contentWidth
        )
        let renderMs = (CFAbsoluteTimeGetCurrent() - renderStart) * 1000.0

        let viewport = ReaderBenchmarkHarness.NativeViewport(themeSnapshot: snapshot)
        defer { viewport.teardown() }
        let (layoutDisplayMs, displayedNativePixels) = viewport.attachAndDisplayFirstViewport(
            attributedString: primaryRendered.attributedString
        )
        let firstReadableMem = ReaderBenchmarkHarness.currentMemorySnapshot()

        // Collect real Mermaid diagram sources from primary + optional additional documents.
        var includedPaths = [primaryRelativePath]
        var allDiagrams = primaryRendered.mermaidDiagrams
        for extraPath in additionalRelativePaths where allDiagrams.count < Self.maxCorpusMermaidDiagrams {
            let extraID = DocumentID(libraryID: library.id, relativePath: extraPath)
            guard let loaded = try? DocumentLoader.load(documentID: extraID, in: library),
                  let ast = loaded.parsedDocument else { continue }
            let rendered = await MarkdownDocumentRenderer.render(
                document: ast,
                outline: loaded.outline,
                snapshot: snapshot,
                contentWidth: ReaderBenchmarkHarness.contentWidth
            )
            if !rendered.mermaidDiagrams.isEmpty {
                includedPaths.append(extraPath)
                allDiagrams.append(contentsOf: rendered.mermaidDiagrams)
            }
        }
        let totalDiagramBlocks = allDiagrams.count
        XCTAssertFalse(allDiagrams.isEmpty, "Expected at least one Mermaid diagram to benchmark.")

        // Set up real service #1 with private temporary cache and isolated temporary WKContentRuleListStore.
        let ruleStore1 = try XCTUnwrap(WKContentRuleListStore(url: ruleStore1Dir))
        let renderer1 = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .seconds(20)),
            resources: resources,
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore1 })
        )
        let service1 = MermaidSnapshotService(
            renderer: renderer1,
            cacheDirectoryURL: cacheDir
        )

        // Deduplicate by real MermaidCacheKey so every cold request is a true cold miss (no intra-pass hits).
        var seenKeys = Set<MermaidCacheKey>()
        var requests: [MermaidSnapshotRequest] = []
        for diagram in allDiagrams {
            let req = MermaidSnapshotRequest(
                source: diagram.source,
                theme: themeStyle,
                targetWidth: 680,
                scale: 2.0,
                priority: .visible
            )
            let key = service1.cacheKey(for: req)
            if seenKeys.insert(key).inserted {
                requests.append(req)
                if requests.count >= Self.maxCorpusMermaidDiagrams {
                    break
                }
            }
        }
        XCTAssertFalse(requests.isEmpty)

        // Verify temporary cache directory is genuinely empty and memory cache has zero hits before cold run.
        let preCacheFiles = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        XCTAssertTrue(preCacheFiles.isEmpty, "Temporary Mermaid disk cache must start empty.")
        for req in requests {
            XCTAssertNil(service1.cachedSnapshot(for: req), "Memory cache must be empty before cold render.")
        }

        // 2. Phase 1: Real cold render (WebKit bootstrap + mermaid.min.js + PNG encode + atomic disk write).
        var expectedPNGs: [Data] = []
        expectedPNGs.reserveCapacity(requests.count)
        var coldMisses = 0
        let coldStart = CFAbsoluteTimeGetCurrent()
        for req in requests {
            let outcome = await service1.snapshot(for: req)
            switch outcome {
            case .snapshot(let snap, let fromCache):
                XCTAssertFalse(fromCache, "Cold Mermaid render must not report a cache hit.")
                XCTAssertGreaterThan(snap.intrinsicSize.width, 20)
                XCTAssertGreaterThan(snap.intrinsicSize.height, 20)
                XCTAssertFalse(snap.pngData.isEmpty)
                coldMisses += 1
                expectedPNGs.append(snap.pngData)
            default:
                await service1.invalidate()
                return XCTFail("Expected cold Mermaid snapshot, got \(outcome)")
            }
        }
        let coldRenderMs = (CFAbsoluteTimeGetCurrent() - coldStart) * 1000.0
        let afterColdMem = ReaderBenchmarkHarness.currentMemorySnapshot()

        // Verify real private disk cache entries were written to disk.
        let diskStats = try inspectMermaidDiskCache(at: cacheDir)
        XCTAssertEqual(diskStats.entries, requests.count, "Every cold diagram must persist a .mermaid disk entry.")
        XCTAssertGreaterThan(diskStats.bytes, 0)

        // 3. Phase 2: Warm memory reopen on the same service (real memory LRU hit).
        for req in requests {
            XCTAssertNotNil(service1.cachedSnapshot(for: req), "Expected diagram to reside in memory cache.")
        }
        var memoryHits = 0
        let memoryStart = CFAbsoluteTimeGetCurrent()
        for (index, req) in requests.enumerated() {
            let outcome = await service1.snapshot(for: req)
            switch outcome {
            case .snapshot(let snap, let fromCache):
                XCTAssertTrue(fromCache, "Memory reopen must report a cache hit.")
                XCTAssertEqual(snap.pngData, expectedPNGs[index])
                memoryHits += 1
            default:
                await service1.invalidate()
                return XCTFail("Expected warm memory Mermaid cache hit, got \(outcome)")
            }
        }
        let memoryHitMs = (CFAbsoluteTimeGetCurrent() - memoryStart) * 1000.0

        // Tear down service #1 completely (clears memory cache and retires WKWebView, keeps temporary disk cache).
        await service1.invalidate()

        // 4. Phase 3: Warm disk reopen via a brand-new service instance pointing at the same temporary disk cache.
        let ruleStore2 = try XCTUnwrap(WKContentRuleListStore(url: ruleStore2Dir))
        let renderer2 = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .seconds(20)),
            resources: resources,
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore2 })
        )
        let service2 = MermaidSnapshotService(
            renderer: renderer2,
            cacheDirectoryURL: cacheDir
        )
        for req in requests {
            XCTAssertNil(service2.cachedSnapshot(for: req), "Fresh service must have an empty memory cache before disk reopen.")
        }

        var diskHits = 0
        let diskStart = CFAbsoluteTimeGetCurrent()
        for (index, req) in requests.enumerated() {
            let outcome = await service2.snapshot(for: req)
            switch outcome {
            case .snapshot(let snap, let fromCache):
                XCTAssertTrue(fromCache, "Warm disk reopen must report a cache hit.")
                XCTAssertEqual(snap.pngData, expectedPNGs[index])
                diskHits += 1
            default:
                await service2.invalidate()
                return XCTFail("Expected warm disk Mermaid cache hit, got \(outcome)")
            }
        }
        let diskHitMs = (CFAbsoluteTimeGetCurrent() - diskStart) * 1000.0
        for req in requests {
            XCTAssertNotNil(service2.cachedSnapshot(for: req), "Disk hit should promote snapshot into memory cache.")
        }
        let afterDiskMem = ReaderBenchmarkHarness.currentMemorySnapshot()
        let rendererVersion = service2.rendererVersion
        await service2.invalidate()

        let peakBytes = max(
            baselineMem.peakPhysicalFootprintBytes,
            firstReadableMem.peakPhysicalFootprintBytes,
            afterColdMem.peakPhysicalFootprintBytes,
            afterDiskMem.peakPhysicalFootprintBytes,
            baselineMem.physicalFootprintBytes,
            firstReadableMem.physicalFootprintBytes,
            afterColdMem.physicalFootprintBytes,
            afterDiskMem.physicalFootprintBytes
        )
        let deltaBytes = afterColdMem.physicalFootprintBytes > baselineMem.physicalFootprintBytes
            ? afterColdMem.physicalFootprintBytes - baselineMem.physicalFootprintBytes
            : 0

        let payload = ReaderBenchmarkHarness.MermaidBenchmarkPayload(
            schemaVersion: Self.schemaVersion,
            workload: workload,
            documentPaths: includedPaths,
            diagrams: requests.count,
            totalDiagramBlocks: totalDiagramBlocks,
            rendererVersion: rendererVersion,
            loadMs: ReaderBenchmarkHarness.round2(loadMs),
            renderMs: ReaderBenchmarkHarness.round2(renderMs),
            layoutDisplayMs: ReaderBenchmarkHarness.round2(layoutDisplayMs),
            firstReadableMs: ReaderBenchmarkHarness.round2(loadMs + renderMs + layoutDisplayMs),
            displayedNativePixels: displayedNativePixels,
            cache: ReaderBenchmarkHarness.MermaidCacheSummary(
                coldRenderMs: ReaderBenchmarkHarness.round2(coldRenderMs),
                coldMisses: coldMisses,
                memoryHitMs: ReaderBenchmarkHarness.round2(memoryHitMs),
                memoryHits: memoryHits,
                diskHitMs: ReaderBenchmarkHarness.round2(diskHitMs),
                diskHits: diskHits,
                diskCacheEntries: diskStats.entries,
                diskCacheBytes: diskStats.bytes
            ),
            memoryMiB: ReaderBenchmarkHarness.MermaidMemoryReport(
                baselineFootprint: baselineMem.physicalFootprintMiB,
                afterFirstReadableFootprint: firstReadableMem.physicalFootprintMiB,
                afterColdRenderFootprint: afterColdMem.physicalFootprintMiB,
                afterDiskReopenFootprint: afterDiskMem.physicalFootprintMiB,
                peakFootprint: ReaderBenchmarkHarness.bytesToMiB(peakBytes),
                deltaFootprint: ReaderBenchmarkHarness.bytesToMiB(deltaBytes),
                resident: afterDiskMem.residentMiB
            )
        )
        try ReaderBenchmarkHarness.emit(payload)
    }

    private func inspectMermaidDiskCache(at cacheDir: URL) throws -> (entries: Int, bytes: Int) {
        let urls = try FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        var entries = 0
        var totalBytes = 0
        for url in urls where url.pathExtension == "mermaid" {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values.isRegularFile == true {
                entries += 1
                totalBytes += values.fileSize ?? 0
            }
        }
        return (entries, totalBytes)
    }

    // MARK: - Opt-In Benchmarks

    @MainActor
    func testSyntheticTwoMiBReaderBenchmark() async throws {
        try requireBenchmarkOptIn()
        let tempRoot = try makeTempDirectory(prefix: "NeonInkBenchSynthetic2MiB")
        let finalHeading = "End of synthetic 2 MiB benchmark document"
        let docURL = tempRoot.appendingPathComponent("exact-2mib.md")
        try writeTemporaryTwoMiBMarkdown(at: docURL, finalHeading: finalHeading)

        let library = LibraryRecord(displayName: "SyntheticBench", rootPath: tempRoot.path)
        try await measureDocumentWorkload(
            workload: "synthetic_2mib",
            library: library,
            relativePath: "exact-2mib.md",
            expectedFinalHeading: finalHeading
        )
    }

    @MainActor
    func testMermaidCacheLifecycleBenchmark() async throws {
        try requireBenchmarkOptIn()
        let tempRoot = try makeTempDirectory(prefix: "NeonInkBenchMermaidDoc")
        let docURL = tempRoot.appendingPathComponent("DiagramPlan.md")
        try writeTemporaryMermaidDocument(at: docURL)

        let library = LibraryRecord(displayName: "SyntheticMermaidBench", rootPath: tempRoot.path)
        try await measureMermaidCacheWorkload(
            workload: "mermaid_cache",
            library: library,
            primaryRelativePath: "DiagramPlan.md",
            additionalRelativePaths: []
        )
    }

    @MainActor
    func testCorpusTwoMiBReaderBenchmark() async throws {
        try requireBenchmarkOptIn()
        let corpusRoot = try requireCorpusRootURL()
        let harborURL = corpusRoot.appendingPathComponent("Harbor", isDirectory: true)
        let harbor = LibraryRecord(displayName: "Harbor", rootPath: harborURL.path)

        try await measureDocumentWorkload(
            workload: "corpus_2mib",
            library: harbor,
            relativePath: "archive/2097152.md",
            expectedFinalHeading: "End of survey 2097152"
        )
    }

    @MainActor
    func testCorpusMermaidCacheBenchmark() async throws {
        try requireBenchmarkOptIn()
        let corpusRoot = try requireCorpusRootURL()
        let harborURL = corpusRoot.appendingPathComponent("Harbor", isDirectory: true)
        let harbor = LibraryRecord(displayName: "Harbor", rootPath: harborURL.path)

        let docs = try LibraryFileSystem.scanLibrary(harbor).get()
        let nonArchiveMarkdown = docs
            .filter { $0.format == .markdown && !$0.relativePath.hasPrefix("archive/") }
            .map(\.relativePath)
            .sorted()

        let preferredPrimary = "survey/Guide.md"
        let primaryPath = nonArchiveMarkdown.contains(preferredPrimary)
            ? preferredPrimary
            : try XCTUnwrap(nonArchiveMarkdown.first, "Expected at least one non-archive Markdown document in Harbor.")
        let additionalPaths = nonArchiveMarkdown.filter { $0 != primaryPath }

        try await measureMermaidCacheWorkload(
            workload: "corpus_mermaid",
            library: harbor,
            primaryRelativePath: primaryPath,
            additionalRelativePaths: additionalPaths
        )
    }
}
