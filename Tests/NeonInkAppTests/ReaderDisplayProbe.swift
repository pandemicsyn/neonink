import AppKit
@testable import NeonInk
import QuartzCore
import XCTest

/// Optional on-display counterpart to the offscreen benchmark. Both timestamps
/// are needed: the main run loop can deliver an on-time frame's callback late.
@MainActor
final class ReaderDisplayProbe: NSObject {
    private static let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

    private let coordinator: SelectableReaderView.Coordinator
    private let scrollView: NSScrollView
    private let screen: NSScreen
    private let expectedScreenID: CGDirectDisplayID?
    private let hz: Int
    private let expectedBackingScale: CGFloat
    private let expectedContentSize: NSSize
    private let documentRevision: String
    private let length: Int
    private var verifiedScreen: NSScreen?
    private var baselineViewportSize: NSSize?
    private var previous: (display: Double, host: Double)?
    private var intervals: [(display: Double, host: Double)] = []
    private var positions: [CGFloat] = []
    private var failureReason: String?

    init(
        scrollView: NSScrollView,
        coordinator: SelectableReaderView.Coordinator,
        length: Int,
        screen: NSScreen,
        documentRevision: String
    ) {
        self.scrollView = scrollView
        self.coordinator = coordinator
        self.length = length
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

    @objc private func tick(_ link: CADisplayLink) {
        let now = (display: link.timestamp, host: CACurrentMediaTime())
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
        intervals.append(((now.display - previous.display) * 1000, (now.host - previous.host) * 1000))
        let frame = intervals.count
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
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .transient]
        panel.setFrame(Self.centeredFrame(size: panel.frame.size, in: screen.visibleFrame), display: false)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        func pumpEvents() {
            for _ in 0..<100 {
                guard let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) else { break }
                NSApp.sendEvent(event)
            }
        }
        let settleDeadline = ContinuousClock.now + .milliseconds(500)
        while ContinuousClock.now < settleDeadline {
            pumpEvents()
            scrollView.layoutSubtreeIfNeeded()
            if verifyDisplayState(for: panel, clip: scrollView.contentView, expectedScreenID: expectedScreenID) == nil {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        scrollView.layoutSubtreeIfNeeded()
        if let baselineFailure = verifyDisplayState(for: panel, clip: scrollView.contentView, expectedScreenID: expectedScreenID) {
            return XCTFail("Live display baseline verification failed (\(baselineFailure)).")
        }
        let settledViewport = scrollView.contentView.bounds.size
        baselineViewportSize = settledViewport
        intervals.reserveCapacity(4 * hz)
        positions.reserveCapacity(5)
        let link = scrollView.displayLink(target: self, selector: #selector(tick))
        defer { link.invalidate() }
        let rate = Float(hz)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        let deadline = ContinuousClock.now + .seconds(12)
        while intervals.count < 4 * hz, failureReason == nil, ContinuousClock.now < deadline {
            pumpEvents()
            try await Task.sleep(for: .milliseconds(100))
        }
        if let failureReason {
            return XCTFail(
                "The display changed or the reader was occluded during the measurement "
                    + "(\(failureReason); intervals=\(intervals.count)/\(4 * hz), positions=\(positions.count))."
            )
        }
        positions.append(scrollView.contentView.bounds.minY)
        guard intervals.count == 4 * hz, positions.count == 5 else {
            return XCTFail(
                "The display changed, stopped or the reader was occluded during the measurement "
                    + "(intervals=\(intervals.count)/\(4 * hz), positions=\(positions.count))."
            )
        }
        guard zip(positions, positions.dropFirst()).allSatisfy(<) else {
            return XCTFail("Scrolls and both jumps must move forward.")
        }
        // The last sampled jump is still on screen. Repeat both once sampling is over,
        // so checking where they land adds nothing to the measured frames.
        let destinations = [length / 2, length * 85 / 100]
        guard shows(destinations[1]) else {
            return XCTFail("The second jump stopped before its text.")
        }
        for destination in destinations {
            coordinator.applyScrollTarget(.characterOffset(destination))
            // The reader places the line on the next main queue turn.
            await mainQueueTurn()
            guard shows(destination) else {
                return XCTFail("A jump to character \(destination) stopped before its text.")
            }
        }
        let budget = 1000.0 / Double(hz)
        for (index, phase) in ["idle", "scroll", "fast_scroll", "cold_jumps"].enumerated() {
            let slice = intervals[(index * hz)..<((index + 1) * hz)]
            let result: [String: Any] = [
                "phase": phase,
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

    private func shows(_ offset: Int) -> Bool {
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
