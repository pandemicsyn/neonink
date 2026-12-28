import AppKit
import NeonInkCore
@testable import NeonInkRendering
import XCTest

final class ThemeAppKitTests: XCTestCase {
    func testCodeSampleUsesReaderSyntaxWithAndWithoutExtendedColors() throws {
        var colors = ThemeCatalog.resolveColors(for: try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper")))
        colors.accent = try XCTUnwrap(HexColor("#FF0000"))
        colors.codeText = try XCTUnwrap(HexColor("#000000"))
        let basic = MarkdownDocumentRenderer.syntaxColors(for: colors, useExtendedPalette: false)
        XCTAssertEqual(basic.keyword, colors.accent.nsColor)
        XCTAssertEqual(basic.number, colors.text.nsColor.blended(withFraction: 0.5, of: colors.accent.nsColor))
        XCTAssertEqual(MarkdownDocumentRenderer.sampleCodeColor(basic.keyword, colors: colors), colors.accent.nsColor)
        XCTAssertEqual(MarkdownDocumentRenderer.sampleCodeColor(colors.text.nsColor, colors: colors), colors.codeText.nsColor)
        let extended = MarkdownDocumentRenderer.syntaxColors(for: colors, useExtendedPalette: true)
        XCTAssertEqual(extended.keyword, colors.syntaxKeyword.nsColor)
        XCTAssertEqual(extended.number, colors.syntaxNumber.nsColor)
    }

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
