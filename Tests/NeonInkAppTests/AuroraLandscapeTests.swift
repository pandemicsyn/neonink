import Combine
import Metal
@testable import NeonInk
import XCTest

@MainActor
final class AuroraLandscapeTests: XCTestCase {
    func testLandscapePowerChangesReachViewsOnMainQueue() async {
        let center = NotificationCenter()
        let received = expectation(description: "Power change delivered")
        let subscription = center.landscapePowerChanges.sink { @Sendable _ in
            XCTAssertTrue(Thread.isMainThread)
            received.fulfill()
        }
        defer { subscription.cancel() }
        DispatchQueue.global().async {
            center.post(name: .NSProcessInfoPowerStateDidChange, object: ProcessInfo.processInfo)
        }
        await fulfillment(of: [received], timeout: 5)
    }

    func testWelcomeMotionAvailabilityPreservesManualPauseThroughPowerChanges() {
        var motion = WelcomeMotion(lowPower: false)
        XCTAssertTrue(motion.available(reduceMotion: false))
        XCTAssertFalse(motion.available(reduceMotion: true))
        for paused in [false, true] {
            motion.paused = paused
            motion.lowPower = true
            XCTAssertFalse(motion.available(reduceMotion: false))
            motion.lowPower = false
            XCTAssertTrue(motion.available(reduceMotion: false))
            XCTAssertEqual(motion.paused, paused)
        }
    }

    func testEntranceCountsOnlyVisibleUnpausedTime() {
        var clock = AuroraClock()
        XCTAssertEqual(clock.frame(at: 100), .zero)
        clock.setRunning(true, at: 100)
        clock.setRunning(true, at: 100.5)
        clock.setRunning(false, at: 101)
        clock.setRunning(false, at: 102)
        XCTAssertEqual(clock.frame(at: 200), SIMD2(1, 0.5))
        clock.setRunning(true, at: 200)
        XCTAssertEqual(clock.frame(at: 201), SIMD2(2, 1))
        XCTAssertEqual(clock.frame(at: 202), SIMD2(3, 1))
    }

    func testReaderSlowsFadesAndWakesFromInterruptedFade() {
        var clock = ReaderSkyClock()
        clock.setVisible(true, at: 0)
        XCTAssertEqual(clock.frame(at: 0, speed: 1), SIMD2(0, 1))
        XCTAssertEqual(clock.frame(at: 40, speed: 1), SIMD2(33, 1))
        XCTAssertEqual(clock.frame(at: 65, speed: 1), SIMD2(40.5, 0.5))
        clock.interact(at: 65, speed: 1)
        clock.interact(at: 65.5, speed: 1)
        XCTAssertEqual(clock.brightness(at: 66), 0.75)
        XCTAssertEqual(clock.brightness(at: 67), 1)
        XCTAssertFalse(clock.isAsleep(at: 135))
        XCTAssertTrue(clock.isAsleep(at: 135.5))
        XCTAssertEqual(clock.brightness(at: 150), 0)
        clock.interact(at: 150, speed: 1)
        XCTAssertFalse(clock.isAsleep(at: 150))
        XCTAssertEqual(clock.brightness(at: 151), 0.5)
    }

    func testHiddenTimeDoesNotAdvanceMotionOrResetDeadline() {
        var clock = ReaderSkyClock()
        clock.setVisible(true, at: 10)
        _ = clock.frame(at: 10, speed: 2)
        XCTAssertEqual(clock.frame(at: 11, speed: 2).x, 2)
        clock.setVisible(false, at: 11)
        clock.setVisible(true, at: 90)
        XCTAssertEqual(clock.frame(at: 90, speed: 2), SIMD2(2, 0))
        XCTAssertTrue(clock.isAsleep(at: 90))
    }

    func testShaderCompilesOnMetal() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal unavailable")
        let pipeline = await AuroraPipeline.prepare()
        let cached = await AuroraPipeline.prepare()
        XCTAssertNotNil(pipeline)
        XCTAssertTrue(pipeline?.state === cached?.state)
        XCTAssertEqual(MemoryLayout<AuroraPipeline.Uniforms>.stride, 80)
    }
}
