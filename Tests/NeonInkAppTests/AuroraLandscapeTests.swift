import Metal
@testable import NeonInk
import XCTest

@MainActor
final class AuroraLandscapeTests: XCTestCase {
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

    func testShaderCompilesOnMetal() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Metal unavailable")
        let pipeline = await AuroraPipeline.prepare()
        XCTAssertNotNil(pipeline)
        XCTAssertEqual(MemoryLayout<AuroraPipeline.Uniforms>.stride, 64)
    }
}
