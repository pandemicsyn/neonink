import AppKit
import NeonInkCore
@testable import NeonInkRendering
import XCTest

final class ThemeAppKitTests: XCTestCase {
    func testTranslucentColorRoundTripsThroughSRGB() throws {
        let color = try XCTUnwrap(HexColor("#318AC780"))
        XCTAssertEqual(color.nsColor.colorSpace, .sRGB)
        XCTAssertEqual(HexColor(nsColor: color.nsColor), color)
    }

    func testSystemTypefacesPreserveSizeAndWeight() {
        XCTAssertEqual(ReadingTypeface.systemSans.nsFont(size: 18), NSFont.systemFont(ofSize: 18))
        XCTAssertEqual(ReadingTypeface.monospaced.nsFont(size: 21, weight: .bold),
                       NSFont.monospacedSystemFont(ofSize: 21, weight: .bold))
    }

    func testCustomMeasurePreservesFractionalWidth() {
        let settings = ReadingTypographySettings(columnWidth: 625.5)
        XCTAssertEqual(settings.proseWidth, 625.5)
        XCTAssertEqual(settings.layoutWidth, 625.5)
    }
}
