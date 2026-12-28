import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

final class ResearchPresentationTests: XCTestCase {
    func testBlankSourceFieldsDoNotLeaveSeparators() throws {
        let url = try XCTUnwrap(URL(string: "https://sky.example/"))
        let source = ResearchSource(url: url, title: "Sky", publisher: " ", author: "  ", publishedDate: " Spring 2025 ")
        XCTAssertEqual(source.displayMetadata(), "sky.example · Spring 2025")
        XCTAssertEqual(ResearchSource(url: url, title: "Sky", author: "", publishedDate: "\n").displayMetadata(), "sky.example")
    }

    @MainActor
    func testResultActionsWrapInNarrowOverlay() {
        let colors = ThemeCatalog.baseColors(for: "paper", fallbackAppearance: .light)
        func actions(checkingDraft: Bool) -> ResearchResultActions {
            ResearchResultActions(
                colors: colors, title: "Aurora", expanded: false, checkingDraft: checkingDraft, copied: false,
                read: {}, cite: {}, copy: {}, collect: {}
            )
        }
        let idle = actions(checkingDraft: false)
        let checking = actions(checkingDraft: true)
        let ideal = NSHostingView(rootView: idle).fittingSize
        let sidebar = NSHostingView(rootView: idle.frame(width: 360 - 32)).fittingSize
        let overlay = NSHostingView(rootView: idle.frame(width: 240 - 32)).fittingSize
        XCTAssertGreaterThan(ideal.height, 0)
        XCTAssertEqual(sidebar.height, ideal.height)
        XCTAssertGreaterThanOrEqual(overlay.height, 2 * sidebar.height)
        XCTAssertEqual(NSHostingView(rootView: checking).fittingSize, ideal)
        XCTAssertEqual(NSHostingView(rootView: checking.frame(width: 240 - 32)).fittingSize, overlay)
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
