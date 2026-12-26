import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

final class ResearchPresentationTests: XCTestCase {
    @MainActor
    func testResultActionsWrapInNarrowOverlay() {
        let colors = ThemeCatalog.baseColors(for: "paper", fallbackAppearance: .light)
        let actions = ResearchResultActions(
            colors: colors, title: "Aurora", expanded: false, checkingDraft: false,
            read: {}, cite: {}, copy: {}, collect: {}
        )
        let ideal = NSHostingView(rootView: actions).fittingSize
        let sidebar = NSHostingView(rootView: actions.frame(width: 360 - 32)).fittingSize
        let overlay = NSHostingView(rootView: actions.frame(width: 240 - 32)).fittingSize
        XCTAssertEqual(sidebar.height, ideal.height)
        XCTAssertGreaterThanOrEqual(overlay.height, 2 * sidebar.height)
    }

    @MainActor
    func testCollectSymbolIsAvailable() {
        XCTAssertNotNil(NSImage(systemSymbolName: ReaderTitleBar.collectSymbol, accessibilityDescription: nil))
    }

    func testPublicationDayUsesLocalFormatWithoutTimeZoneShifts() throws {
        let url = try XCTUnwrap(URL(string: "https://sky.example/"))
        for value in ["2025-02-04", "2025-02-04T15:15:28.000Z", "2025-02-04T00:01:00+12:00"] {
            let source = ResearchSource(url: url, title: "Sky", author: "Ava", publishedDate: value)
            XCTAssertEqual(source.displayMetadata(locale: Locale(identifier: "en_US")), "sky.example · Ava · Feb 4, 2025")
            XCTAssertEqual(source.displayMetadata(locale: Locale(identifier: "en_GB")), "sky.example · Ava · 4 Feb 2025")
        }
    }

    func testOtherPublicationLabelsStayIntact() throws {
        let url = try XCTUnwrap(URL(string: "https://sky.example/"))
        for value in ["Spring 2025", "2025-02-30"] {
            let source = ResearchSource(url: url, title: "Sky", publisher: "Sky", publishedDate: value)
            XCTAssertEqual(source.displayMetadata(), "Sky · \(value)")
        }
    }
}
