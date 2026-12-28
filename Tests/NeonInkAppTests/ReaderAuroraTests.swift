import AppKit
@testable import NeonInk
import SwiftUI
import XCTest

@MainActor
final class ReaderAuroraTests: XCTestCase {
    /// Observe the optional recovery button, which appears with the ribbon.
    /// An unordered window may not publish its SwiftUI accessibility tree.
    private struct RecoveryButtonProbe: PrimitiveButtonStyle {
        let visibilityChanged: (Bool, @escaping () -> Void) -> Void

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .onAppear { visibilityChanged(true) { configuration.trigger() } }
                .onDisappear { visibilityChanged(false) { configuration.trigger() } }
        }
    }

    func testFastLoadThenSlowLoadAndReturnToReader() async throws {
        XCTAssertEqual(ReaderAurora.delay, .milliseconds(350))
        let testDelay: Duration = .milliseconds(60)
        var visibility: [Bool] = []
        var mounts = 0
        var returns = 0
        var revealed: ContinuousClock.Instant?
        var press: (() -> Void)?
        @ViewBuilder
        func reader(loading: Bool, delay: Duration? = nil) -> some View {
            if loading {
                ReaderAurora(accent: .blue, delay: delay ?? testDelay, returnToReader: { returns += 1 })
                    .buttonStyle(RecoveryButtonProbe { visible, trigger in
                        visibility.append(visible)
                        guard visible else { return }
                        revealed = .now
                        press = trigger
                    })
                    .onAppear { mounts += 1 }
            } else {
                Text("Sample note")
            }
        }

        let host = NSHostingView(rootView: reader(loading: true))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            XCTFail("Timed out with \(mounts) mounts and visibility \(visibility)", line: line)
        }

        try await waitUntil { mounts == 1 }
        host.rootView = reader(loading: false)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: testDelay * 2)
        XCTAssertTrue(visibility.isEmpty)

        let started = ContinuousClock.now
        host.rootView = reader(loading: true)
        try await waitUntil { mounts == 2 }
        XCTAssertTrue(visibility.isEmpty)
        try await waitUntil { visibility == [true] }
        XCTAssertGreaterThanOrEqual(started.duration(to: try XCTUnwrap(revealed)), testDelay)
        XCTAssertEqual(returns, 0)
        try XCTUnwrap(press)()
        XCTAssertEqual(returns, 1, "Return to Reader did nothing.")
        host.rootView = reader(loading: false)
        try await waitUntil { visibility == [true, false] }
        // A longer delay outlasts both the test delay and the default.
        host.rootView = reader(loading: true, delay: .seconds(30))
        try await waitUntil { mounts == 3 }
        try await Task.sleep(for: ReaderAurora.delay * 2)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(visibility, [true, false], "The loader ignored its delay.")
    }
}
