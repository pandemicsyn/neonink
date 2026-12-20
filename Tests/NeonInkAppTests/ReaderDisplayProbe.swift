import AppKit
@testable import NeonInk
import QuartzCore
import XCTest

/// Optional on-display counterpart to the offscreen benchmark. Both timestamps
/// are needed: the main run loop can deliver an on-time frame's callback late.
@MainActor
final class ReaderDisplayProbe: NSObject {
    private let coordinator: SelectableReaderView.Coordinator
    private let scrollView: NSScrollView
    private let hz: Int
    private let length: Int
    private var previous: (display: Double, host: Double)?
    private var intervals: [(display: Double, host: Double)] = []
    private var visible = 0
    private var positions: [CGFloat] = []

    init(scrollView: NSScrollView, coordinator: SelectableReaderView.Coordinator, length: Int, hz: Int) {
        self.scrollView = scrollView
        self.coordinator = coordinator
        self.length = length
        self.hz = hz
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = (display: link.timestamp, host: CACurrentMediaTime())
        defer { previous = now }
        guard let previous else { return }
        intervals.append(((now.display - previous.display) * 1000, (now.host - previous.host) * 1000))
        if scrollView.window?.occlusionState.contains(.visible) == true { visible += 1 }
        let frame = intervals.count
        let clip = scrollView.contentView
        if frame == 4 * hz {
            link.invalidate()
        } else if frame == 3 * hz || frame == 3 * hz + hz / 2 {
            positions.append(clip.bounds.minY)
            coordinator.applyScrollTarget(.characterOffset(frame == 3 * hz ? length / 2 : length * 85 / 100))
        } else if frame >= hz, frame < 3 * hz {
            if frame == hz || frame == 2 * hz { positions.append(clip.bounds.minY) }
            let speed: CGFloat = frame < 2 * hz ? 2400 : 14000
            clip.scroll(to: CGPoint(x: 0, y: clip.bounds.minY + speed / CGFloat(hz)))
            scrollView.reflectScrolledClipView(clip)
        }
    }

    func run(in panel: NSPanel) async throws {
        // A standalone XCTest process has no NSApplication.run() loop to receive
        // visibility changes. Wait for WindowServer before sampling the panel.
        NSApp.setActivationPolicy(.accessory)
        if !NSApp.isRunning { NSApp.finishLaunching() }
        panel.title = "Neon Ink — Reader performance check"
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.center()
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        func pumpEvents() {
            for _ in 0..<100 {
                guard let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) else { break }
                NSApp.sendEvent(event)
            }
        }
        let settleDeadline = ContinuousClock.now + .milliseconds(500)
        while !panel.occlusionState.contains(.visible), ContinuousClock.now < settleDeadline {
            pumpEvents()
            try await Task.sleep(for: .milliseconds(20))
        }
        let link = scrollView.displayLink(target: self, selector: #selector(tick))
        defer { link.invalidate() }
        let rate = Float(hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        let deadline = ContinuousClock.now + .seconds(12)
        while intervals.count < 4 * hz, ContinuousClock.now < deadline {
            pumpEvents()
            try await Task.sleep(for: .milliseconds(100))
        }
        positions.append(scrollView.contentView.bounds.minY)
        guard intervals.count == 4 * hz, visible == intervals.count, positions.count == 5 else {
            return XCTFail(
                "The display changed, stopped or the reader was occluded during the measurement "
                    + "(intervals=\(intervals.count)/\(4 * hz), visible=\(visible), positions=\(positions.count))."
            )
        }
        XCTAssertTrue(zip(positions, positions.dropFirst()).allSatisfy(<), "Scrolls and both jumps must move forward.")
        let budget = 1000.0 / Double(hz)
        func summary(_ values: [Double]) -> [String: Double] {
            let sorted = values.sorted()
            return [
                "median_ms": sorted[hz / 2],
                "p95_ms": sorted[Int(ceil(Double(hz) * 0.95)) - 1],
                "max_ms": sorted[hz - 1],
                "over_1_5_frames": Double(sorted.count { $0 > budget * 1.5 })
            ]
        }
        for (index, phase) in ["idle", "scroll", "fast_scroll", "cold_jumps"].enumerated() {
            let slice = intervals[(index * hz)..<((index + 1) * hz)]
            let result: [String: Any] = [
                "phase": phase, "target_hz": hz, "budget_ms": budget, "backing_scale": panel.backingScaleFactor,
                "intervals": hz, "display": summary(slice.map(\.display)), "host": summary(slice.map(\.host))
            ]
            let json = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
            print("[NeonInkDisplay] " + String(decoding: json, as: UTF8.self))
        }
    }
}
