import AppKit
@testable import NeonInk
import QuartzCore
import XCTest

/// Optional on-display counterpart to the offscreen benchmark. Both timestamps
/// are needed: the main run loop can deliver an on-time frame's callback late.
@MainActor
final class ReaderDisplayProbe: NSObject {
    private static let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

    private let jumps: (coordinator: SelectableReaderView.Coordinator, length: Int)?
    private let scrollView: NSScrollView
    private let screen: NSScreen
    private let expectedScreenID: CGDirectDisplayID?
    private let hz: Int
    private let expectedBackingScale: CGFloat
    private let expectedContentSize: NSSize
    private let documentRevision: String
    private let mode: String
    private var phaseCount: Int { jumps == nil ? 3 : 4 }
    private var verifiedScreen: NSScreen?
    private var baselineViewportSize: NSSize?
    private var previous: (display: Double, host: Double, cpu: Double)?
    private var intervals: [(display: Double, host: Double, cpu: Double)] = []
    private var positions: [CGFloat] = []
    private var failureReason: String?

    init(
        scrollView: NSScrollView,
        mode: String,
        jumps: (coordinator: SelectableReaderView.Coordinator, length: Int)? = nil,
        screen: NSScreen,
        documentRevision: String
    ) {
        self.scrollView = scrollView
        self.mode = mode
        self.jumps = jumps
        self.screen = screen
        self.expectedScreenID = Self.screenID(for: screen)
        self.hz = screen.maximumFramesPerSecond
        self.expectedBackingScale = screen.backingScaleFactor
        self.expectedContentSize = scrollView.bounds.size
        self.documentRevision = documentRevision
    }

    static func centeredFrame(size: NSSize, in visibleFrame: NSRect) -> NSRect {
        NSRect(
            x: visibleFrame.origin.x + floor((visibleFrame.width - size.width) / 2),
            y: visibleFrame.origin.y + floor((visibleFrame.height - size.height) / 2),
            width: size.width,
            height: size.height
        )
    }

    private static func screenID(for screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[screenNumberKey] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }

    private func verifyDisplayState(
        for window: NSWindow,
        clip: NSClipView,
        expectedScreenID: CGDirectDisplayID
    ) -> String? {
        if !window.occlusionState.contains(.visible) {
            return "panel occluded"
        }
        guard let actualScreen = window.screen else {
            return "panel has no active screen"
        }
        // Fast-path identical NSScreen instances to avoid per-frame deviceDescription bridging.
        if actualScreen !== verifiedScreen {
            let actualID = Self.screenID(for: actualScreen)
            guard actualID == expectedScreenID else {
                return "panel screen ID \(actualID.map(String.init) ?? "nil") != expected \(expectedScreenID)"
            }
            verifiedScreen = actualScreen
        }
        let actualHz = actualScreen.maximumFramesPerSecond
        if actualHz != hz {
            return "refresh rate \(actualHz) Hz != expected \(hz) Hz"
        }
        let actualScale = window.backingScaleFactor
        if actualScale != expectedBackingScale || actualScreen.backingScaleFactor != expectedBackingScale {
            return "backing scale \(actualScale)/\(actualScreen.backingScaleFactor) != expected \(expectedBackingScale)"
        }
        let actualContentSize = scrollView.bounds.size
        if actualContentSize != expectedContentSize {
            return "content size \(actualContentSize.width)x\(actualContentSize.height) != expected \(expectedContentSize.width)x\(expectedContentSize.height)"
        }
        let actualViewport = clip.bounds.size
        if actualViewport.width <= 0 || actualViewport.height <= 0
            || actualViewport.width > expectedContentSize.width || actualViewport.height > expectedContentSize.height {
            return "viewport \(actualViewport.width)x\(actualViewport.height) invalid for content \(expectedContentSize.width)x\(expectedContentSize.height)"
        }
        if let baselineViewportSize, actualViewport != baselineViewportSize {
            return "viewport \(actualViewport.width)x\(actualViewport.height) != baseline \(baselineViewportSize.width)x\(baselineViewportSize.height)"
        }
        return nil
    }

    static func wheelEvent(_ delta: Int) -> NSEvent? {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: -Int32(delta), wheel2: 0, wheel3: 0),
            let event = NSEvent(cgEvent: cg), event.hasPreciseScrollingDeltas,
            event.scrollingDeltaY == -CGFloat(delta) else { return nil }
        return event
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = (display: link.timestamp, host: CACurrentMediaTime(), cpu: Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6)
        guard failureReason == nil else {
            link.invalidate()
            return
        }
        let clip = scrollView.contentView
        guard let expectedScreenID, let window = scrollView.window else {
            failureReason = "panel window detached"
            link.invalidate()
            return
        }
        if let reason = verifyDisplayState(for: window, clip: clip, expectedScreenID: expectedScreenID) {
            failureReason = reason
            link.invalidate()
            return
        }
        guard let previous else {
            self.previous = now
            return
        }
        self.previous = now
        intervals.append(((now.display - previous.display) * 1000, (now.host - previous.host) * 1000, now.cpu - previous.cpu))
        let frame = intervals.count
        if frame == phaseCount * hz {
            link.invalidate()
        } else if let (coordinator, length) = jumps, frame == 3 * hz || frame == 3 * hz + hz / 2 {
            positions.append(clip.bounds.minY)
            coordinator.applyScrollTarget(.characterOffset(frame == 3 * hz ? length / 2 : length * 85 / 100))
        } else if frame >= hz, frame < 3 * hz {
            if frame == hz, jumps == nil, abs(clip.bounds.minY) > 0.5 {
                failureReason = "Unexpected starting offset \(clip.bounds.minY) after idle"
                link.invalidate()
                return
            }
            if frame == hz || frame == 2 * hz { positions.append(clip.bounds.minY) }
            let speed: CGFloat = frame < 2 * hz ? 2400 : 14000
            if jumps != nil {
                // Preserve the historical reader-only benchmark.
                clip.scroll(to: CGPoint(x: 0, y: clip.bounds.minY + speed / CGFloat(hz)))
                scrollView.reflectScrolledClipView(clip)
            } else {
                // Distribute integer pixel deltas without accumulating rounding error.
                // Deliver locally, never post events to the user's active application.
                let step = frame % hz
                let delta = (step + 1) * Int(speed) / hz - step * Int(speed) / hz
                guard let event = Self.wheelEvent(delta) else {
                    failureReason = "Could not construct precise scroll event"
                    link.invalidate()
                    return
                }
                scrollView.scrollWheel(with: event)
            }
        }
    }

    func run(in panel: NSWindow) async throws {
        guard let expectedScreenID, hz > 0, expectedBackingScale > 0,
              expectedContentSize.width > 0, expectedContentSize.height > 0,
              !documentRevision.isEmpty else {
            return XCTFail("Invalid baseline configuration for live display measurement.")
        }
        // A standalone XCTest process has no NSApplication.run() loop to receive
        // visibility changes. Wait for WindowServer before sampling the panel.
        NSApp.setActivationPolicy(.accessory)
        if !NSApp.isRunning { NSApp.finishLaunching() }
        panel.title = "Neon Ink — Reader performance check"
        let focused = jumps == nil && ProcessInfo.processInfo.environment["NEONINK_SCROLL_FOCUSED"] == "1"
        panel.ignoresMouseEvents = !focused
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        var frame = Self.centeredFrame(size: panel.frame.size, in: screen.visibleFrame)
        // Position the benchmark around the existing pointer without moving it
        // or changing any system cursor preferences.
        let placement = ProcessInfo.processInfo.environment["NEONINK_SCROLL_POINTER"] ?? "center"
        if placement == "outside" {
            frame.origin.x = NSEvent.mouseLocation.x > screen.visibleFrame.midX
                ? screen.visibleFrame.minX : screen.visibleFrame.maxX - frame.width
            guard !frame.contains(NSEvent.mouseLocation) else { throw XCTSkip("No room away from pointer") }
        } else if placement == "note" {
            let area = panel.convertToScreen(scrollView.convert(scrollView.bounds, to: nil))
            frame = panel.frame.offsetBy(dx: NSEvent.mouseLocation.x - area.midX, dy: NSEvent.mouseLocation.y - area.midY)
            guard screen.visibleFrame.contains(frame) else { throw XCTSkip("Move pointer closer to the screen center") }
        }
        panel.setFrame(frame, display: false)
        if focused {
            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(scrollView.documentView)
        } else {
            panel.orderFrontRegardless()
        }
        // The comparison reuses one panel. Ordering out between views can
        // deliver a stale occlusion notification during the next sample.
        defer { if jumps != nil { panel.orderOut(nil) } }
        var cursorEvents = 0
        var cursorTime = 0.0
        func pumpEvents() {
            for _ in 0..<100 {
                guard let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) else { break }
                if event.type == .cursorUpdate {
                    let start = CACurrentMediaTime()
                    NSApp.sendEvent(event)
                    cursorTime += CACurrentMediaTime() - start
                    cursorEvents += 1
                } else {
                    NSApp.sendEvent(event)
                }
            }
        }
        let settleDeadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < settleDeadline {
            pumpEvents()
            scrollView.layoutSubtreeIfNeeded()
            if jumps != nil || ContinuousClock.now >= settleDeadline - .milliseconds(250),
               verifyDisplayState(for: panel, clip: scrollView.contentView, expectedScreenID: expectedScreenID) == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        scrollView.layoutSubtreeIfNeeded()
        if let baselineFailure = verifyDisplayState(for: panel, clip: scrollView.contentView, expectedScreenID: expectedScreenID) {
            return XCTFail("Live display baseline verification failed (\(baselineFailure)).")
        }
        if focused, !NSApp.isActive || !panel.isKeyWindow {
            return XCTFail("The comparison window did not receive focus.")
        }
        // Becoming first responder can reveal the first line at the top
        // of the clip, scrolling past the reader's 28-point inset.
        if focused, abs(scrollView.contentView.bounds.minY) > 0.5 {
            scrollView.documentView?.scroll(.zero)
            scrollView.layoutSubtreeIfNeeded()
        }
        cursorEvents = 0
        cursorTime = 0
        let pointer = NSEvent.mouseLocation
        let settledViewport = scrollView.contentView.bounds.size
        baselineViewportSize = settledViewport
        intervals.reserveCapacity(phaseCount * hz)
        positions.reserveCapacity(5)
        let link = scrollView.displayLink(target: self, selector: #selector(tick))
        defer { link.invalidate() }
        let rate = Float(hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        let deadline = ContinuousClock.now + .seconds(12)
        while intervals.count < phaseCount * hz, failureReason == nil, ContinuousClock.now < deadline {
            pumpEvents()
            // Batching cursor events for 100 ms can create artificial hitches.
            try await Task.sleep(for: .milliseconds(jumps == nil ? 1 : 100))
        }
        if let failureReason {
            return XCTFail(
                "The display changed or the reader was occluded during the measurement "
                    + "(\(failureReason); intervals=\(intervals.count)/\(phaseCount * hz), positions=\(positions.count))."
            )
        }
        let area = panel.convertToScreen(scrollView.convert(scrollView.bounds, to: nil))
        let overNote = area.contains(pointer)
        if focused, !NSApp.isActive || !panel.isKeyWindow {
            return XCTFail("The comparison window lost focus.")
        }
        print("[NeonInkCursor] \(mode) focused=\(focused) events=\(cursorEvents) dispatch_ms=\(cursorTime * 1000)")
        if placement != "center" {
            XCTAssertEqual(overNote, placement == "note")
            XCTAssertEqual(pointer, NSEvent.mouseLocation)
        }
        positions.append(scrollView.contentView.bounds.minY)
        guard intervals.count == phaseCount * hz, positions.count == (jumps == nil ? 3 : 5) else {
            return XCTFail(
                "The display changed, stopped or the reader was occluded during the measurement "
                    + "(intervals=\(intervals.count)/\(phaseCount * hz), positions=\(positions.count))."
            )
        }
        guard zip(positions, positions.dropFirst()).allSatisfy(<) else {
            return XCTFail("Each measured scroll or jump must move forward.")
        }
        if let (coordinator, length) = jumps {
            // The last sampled jump is still on screen. Repeat both once sampling is over,
            // so checking where they land adds nothing to the measured frames.
            let destinations = [length / 2, length * 85 / 100]
            guard shows(destinations[1], coordinator: coordinator) else {
                return XCTFail("The second jump stopped before its text.")
            }
            for destination in destinations {
                coordinator.applyScrollTarget(.characterOffset(destination))
                // The reader places the line on the next main queue turn.
                await mainQueueTurn()
                guard shows(destination, coordinator: coordinator) else {
                    return XCTFail("A jump to character \(destination) stopped before its text.")
                }
            }
        }
        var travel: [CGFloat] = [0, positions[1] - positions[0], positions[2] - positions[1]]
        if jumps != nil { travel.append(positions[4] - positions[2]) }
        let budget = 1000.0 / Double(hz)
        for (index, phase) in ["idle", "scroll", "fast_scroll", "cold_jumps"].prefix(phaseCount).enumerated() {
            let slice = intervals[(index * hz)..<((index + 1) * hz)]
            let result: [String: Any] = [
                "mode": mode,
                "pointer_over_note": overNote,
                "focused": focused,
                "input": jumps == nil ? "precise_wheel" : "clip",
                "phase": phase,
                "travel_points": travel[index],
                "main_cpu": Self.summary(slice.map(\.cpu), budget: budget),
                "target_hz": hz,
                "budget_ms": budget,
                "backing_scale": Double(expectedBackingScale),
                "viewport_points": [Double(settledViewport.width), Double(settledViewport.height)],
                "document_revision": documentRevision,
                "intervals": hz,
                "display": Self.summary(slice.map(\.display), budget: budget),
                "host": Self.summary(slice.map(\.host), budget: budget)
            ]
            let json = try JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
            print("[NeonInkDisplay] " + String(decoding: json, as: UTF8.self))
        }
    }

    private func shows(_ offset: Int, coordinator: SelectableReaderView.Coordinator) -> Bool {
        scrollView.layoutSubtreeIfNeeded()
        return NSLocationInRange(offset, coordinator.visibleCharacters())
    }

    static func summary(_ values: [Double], budget: Double) -> [String: Double] {
        let sorted = values.sorted()
        let count = sorted.count
        precondition(count > 0)
        return [
            "median_ms": (sorted[(count - 1) / 2] + sorted[count / 2]) / 2,
            "p95_ms": sorted[Int(ceil(Double(count) * 0.95)) - 1],
            "max_ms": sorted[count - 1],
            "over_1_5_frames": Double(sorted.count { $0 > budget * 1.5 })
        ]
    }
}
