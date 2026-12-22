import Foundation
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class AppearanceSettingsViewTests: XCTestCase {
    func testEveryBuiltInThemeHasADistinctLoadableIcon() throws {
        let matches = try ThemeCatalog.builtInThemes.map { theme in
            let icon = try XCTUnwrap(AppIcon.matching(theme))
            XCTAssertEqual(icon.displayName, theme.name)
            XCTAssertTrue(try XCTUnwrap(icon.image).isValid)
            return icon
        }
        XCTAssertEqual(matches.count, AppIcon.allCases.count)
        XCTAssertEqual(Set(matches), Set(AppIcon.allCases))
    }

    func testDirectChoicesOverrideSystemAndRestoreTheOppositeThemeWhenFollowingMacOS() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        store.updateSystemColorScheme(.dark)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "midnight")
        XCTAssertTrue(store.activeThemeSnapshot.useExtendedPalette)

        store.selectTheme(id: "porcelain", for: .light)
        XCTAssertEqual(store.appearance.mode, .light)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .light)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "porcelain")
        XCTAssertTrue(store.activeThemeSnapshot.useExtendedPalette)
        XCTAssertEqual(persistence.load().appearance, store.appearance)

        store.setAppearanceMode(.system)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "midnight")
        store.selectTheme(id: "neon", for: .dark)
        XCTAssertEqual(store.appearance.mode, .dark, "An explicit selection pins even the current side.")
        store.updateSystemColorScheme(.light)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "neon")
        store.setAppearanceMode(.system)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .light)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "porcelain")
        store.updateSystemColorScheme(.dark)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "neon")

        store.setAppearanceMode(.dark)
        store.selectTheme(id: "daybreak", for: .light)
        XCTAssertEqual(store.appearance.mode, .light)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "daybreak")
        store.selectTheme(id: "aurora", for: .dark)
        XCTAssertEqual(store.appearance.mode, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "aurora")
        store.selectTheme(id: "daybreak", for: .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "aurora", "Invalid selections leave the active theme intact.")
    }

    func testPreviewAndCustomThemesRespectExplicitChoicesAndSavedPaletteOptOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        store.updateSystemColorScheme(.light)
        let neon = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "neon"))
        store.beginLivePreview(theme: neon, useExtendedPalette: true)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        store.setAppearanceMode(.system)
        XCTAssertNil(store.livePreviewOverride)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .light)

        let custom = store.duplicateTheme(neon)
        XCTAssertEqual(store.appearance.mode, .system)
        store.saveCustomTheme(custom)
        XCTAssertEqual(store.appearance.mode, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, custom.id)
        XCTAssertEqual(AppIcon.matching(custom), .neon)
        store.setExtendedPalette(false, for: .dark)
        store.beginLivePreview(theme: try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper")), useExtendedPalette: true)
        store.selectTheme(id: "silver", for: .dark)
        XCTAssertNil(store.livePreviewOverride)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "silver")
        XCTAssertFalse(store.activeThemeSnapshot.useExtendedPalette)
        XCTAssertFalse(persistence.load().appearance.useExtendedDarkPalette)
        XCTAssertTrue(persistence.load().appearance.useExtendedLightPalette)
    }

    func testDuplicateAndLivePreviewKeepHandpickedLandscape() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        var source = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "ember"))
        source.landscape = .automatic(for: ThemeCatalog.resolveColors(for: source))
        source.landscape?.primary = try XCTUnwrap(HexColor("#F4637A"))
        let custom = store.duplicateTheme(source)
        XCTAssertEqual(custom.landscape, source.landscape)
        XCTAssertEqual(persistence.load().appearance.customThemes.first?.landscape, source.landscape)
        let original = store.activeThemeSnapshot
        store.beginLivePreview(theme: custom, useExtendedPalette: false)
        XCTAssertEqual(store.activeThemeSnapshot.theme.landscape, source.landscape)
        store.endLivePreview()
        XCTAssertEqual(store.activeThemeSnapshot, original)
    }

    func testPreviewKeepsSelectionOnSavedTheme() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        store.systemColorScheme = .dark
        store.appearance = AppearancePreferences(selectedDarkThemeID: "ember")
        let view = AppearanceSettingsView(store: store)
        XCTAssertEqual(view.selectedTheme.id, "ember")
        store.beginLivePreview(theme: try XCTUnwrap(ThemeCatalog.builtInTheme(id: "daybreak")), useExtendedPalette: true)
        XCTAssertEqual(view.selectedTheme.id, "ember")
        store.endLivePreview()
        store.appearance.mode = .light
        XCTAssertEqual(view.selectedTheme.id, "paper")
    }
}
