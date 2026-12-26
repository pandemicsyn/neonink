import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class ReadingSettingsTests: XCTestCase {
    func testStandardRolesAreGroupedExactlyOnceAndExtendedRolesStaySeparate() {
        let sections = ThemeColorSection.allCases.flatMap(\.roles)
        XCTAssertEqual(Set(sections), Set(ThemeColorRole.standardRoles))
        XCTAssertEqual(sections.count, Set(sections).count)
        XCTAssertTrue(ThemeColorSection.navigation.roles.contains(.listBackground))
        XCTAssertFalse(ThemeColorSection.code.roles.contains(.syntaxType))
    }

    func testExactColorEntryDoesNotApplyPartialInput() {
        XCTAssertEqual(ThemeColorSection.parseValue("  00b5D8 "), HexColor("#00B5D8"))
        XCTAssertEqual(ThemeColorSection.parseValue("#FFFF0033"), HexColor("#FFFF0033"))
        for partial in ["", "#", "#000", "FFFFFFF", "#nothex", "##AAAAAA"] {
            XCTAssertNil(ThemeColorSection.parseValue(partial))
        }
    }

    func testReadingMeasureRespectsNarrowInspectorLayoutsAndCapsWideOnes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        let desired = store.activeThemeSnapshot.typography.layoutWidth
        for width: CGFloat in [250, 340, 780, 1280] {
            let metrics = SelectableReaderView.Coordinator.columnMetrics(viewportWidth: width, desiredColumnWidth: desired)
            store.lastReaderContentWidth = metrics.effectiveTextWidth
            XCTAssertEqual(store.effectiveRenderWidth, min(desired, metrics.effectiveTextWidth))
        }
    }

    func testReadingAndPreviewPreserveTheSelectedPair() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")),
                             changeMonitor: LibraryChangeMonitor(), autoLaunchRestore: false)
        store.themes.systemColorScheme = .dark
        XCTAssertEqual(store.themes.appliedThemeDescription, "Using Midnight · follows system")
        let original = store.appearance
        var sample = original.resolvedTheme(for: .light)
        sample.name = "Temporary"
        sample.overrides[.listBackground] = HexColor("#FFCC00")
        store.themes.beginLivePreview(theme: sample, useExtendedPalette: true)
        XCTAssertEqual(store.themes.appliedThemeDescription, "Previewing Temporary")
        XCTAssertEqual(store.activeColors.listBackground, HexColor("#FFCC00"))
        store.themes.endLivePreview()
        XCTAssertEqual(store.themes.appliedThemeDescription, "Using Midnight · follows system")
        XCTAssertEqual(store.appearance, original)
        store.themes.updateTypography { $0.fontSize = 20 }
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, 20)
        XCTAssertEqual(store.activeThemeSnapshot.theme, original.resolvedTheme(for: .dark))
        store.themes.systemColorScheme = .light
        XCTAssertEqual(store.themes.appliedThemeDescription, "Using Paper · follows system")
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, 20)
    }
}
