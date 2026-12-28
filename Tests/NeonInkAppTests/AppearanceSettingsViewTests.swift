import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class AppearanceSettingsViewTests: XCTestCase {
    func testLiveCollisionOverridesOriginalDuplicateNotice() {
        let existing = ["Night", "Day"]
        XCTAssertEqual(ThemeImportNameNotice.notice(name: "Night 2", existing: existing, wasDuplicate: true), .renamed)
        XCTAssertEqual(ThemeImportNameNotice.notice(name: " day ", existing: existing, wasDuplicate: true), .collision)
    }

    func testUndoClearsInvalidHexThatWouldMaskTheRestoredColorAndDisableSave() throws {
        let original = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper"))
        let newer = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "ember"))
        var stack = [original, newer]
        var invalid: [ThemeColorRole: String] = [.text: "#XYZ"]
        XCTAssertEqual(ThemeEditorSheet.undo(&stack, invalidEntries: &invalid), newer)
        XCTAssertTrue(invalid.isEmpty)
        XCTAssertEqual(stack, [original])
        XCTAssertEqual(ThemeEditorSheet.undo(&stack, invalidEntries: &invalid), original)
        XCTAssertTrue(stack.isEmpty)
        XCTAssertNil(ThemeEditorSheet.undo(&stack, invalidEntries: &invalid))
    }

    func testEveryBuiltInThemeHasADistinctLoadableIcon() throws {
        let matches = try ThemeCatalog.builtInThemes.map { theme in
            let icon = try XCTUnwrap(AppIcon.matching(theme))
            XCTAssertEqual(icon.displayName, theme.name)
            XCTAssertTrue(try XCTUnwrap(icon.image).isValid)
            return icon
        }
        XCTAssertEqual(matches.count, AppIcon.allCases.count)
        XCTAssertEqual(Set(matches), Set(AppIcon.allCases))
        let artwork = try AppIcon.allCases.map { try pixels(of: XCTUnwrap($0.image)) }
        XCTAssertEqual(Set(artwork).count, AppIcon.allCases.count)
    }

    private func pixels(of image: NSImage) throws -> Data {
        let side = 64
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: side * 4, bitsPerPixel: 32
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.current?.flushGraphics()
        let data = Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: side * side * 4)
        XCTAssertTrue(data.contains { $0 != 0 }, "The icon drew nothing.")
        return data
    }

    func testDirectChoicesOverrideSystemAndRestoreTheOppositeThemeWhenFollowingMacOS() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        store.themes.updateSystemColorScheme(.dark)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "midnight")
        XCTAssertTrue(store.activeThemeSnapshot.useExtendedPalette)

        store.themes.selectTheme(id: "porcelain", for: .light)
        XCTAssertEqual(store.appearance.mode, .light)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .light)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "porcelain")
        XCTAssertTrue(store.activeThemeSnapshot.useExtendedPalette)
        XCTAssertEqual(persistence.load().appearance, store.appearance)

        store.themes.setAppearanceMode(.system)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "midnight")
        store.themes.selectTheme(id: "neon", for: .dark)
        XCTAssertEqual(store.appearance.mode, .dark, "An explicit selection pins even the current side.")
        store.themes.updateSystemColorScheme(.light)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "neon")
        store.themes.setAppearanceMode(.system)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .light)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "porcelain")
        store.themes.updateSystemColorScheme(.dark)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "neon")

        store.themes.setAppearanceMode(.dark)
        store.themes.selectTheme(id: "daybreak", for: .light)
        XCTAssertEqual(store.appearance.mode, .light)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "daybreak")
        store.themes.selectTheme(id: "aurora", for: .dark)
        XCTAssertEqual(store.appearance.mode, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "aurora")
        store.themes.selectTheme(id: "daybreak", for: .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "aurora", "Invalid selections leave the active theme intact.")
    }

    func testPreviewAndCustomThemesRespectExplicitChoicesAndSavedPaletteOptOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        store.themes.updateSystemColorScheme(.light)
        let neon = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "neon"))
        store.themes.beginLivePreview(theme: neon, useExtendedPalette: true)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .dark)
        store.themes.setAppearanceMode(.system)
        XCTAssertNil(store.themes.livePreviewOverride)
        XCTAssertEqual(store.preferredSwiftUIColorScheme, .light)

        let custom = store.themes.duplicateTheme(neon)
        XCTAssertEqual(store.appearance.mode, .system)
        store.themes.saveCustomTheme(custom)
        XCTAssertEqual(store.appearance.mode, .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, custom.id)
        XCTAssertEqual(AppIcon.matching(custom), .neon)
        store.themes.setExtendedPalette(false, for: .dark)
        store.themes.beginLivePreview(theme: try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper")), useExtendedPalette: true)
        store.themes.selectTheme(id: "silver", for: .dark)
        XCTAssertNil(store.themes.livePreviewOverride)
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
        let custom = store.themes.duplicateTheme(source)
        XCTAssertEqual(custom.landscape, source.landscape)
        XCTAssertEqual(persistence.load().appearance.customThemes.first?.landscape, source.landscape)
        let original = store.activeThemeSnapshot
        store.themes.beginLivePreview(theme: custom, useExtendedPalette: false)
        XCTAssertEqual(store.activeThemeSnapshot.theme.landscape, source.landscape)
        store.themes.endLivePreview()
        XCTAssertEqual(store.activeThemeSnapshot, original)
    }

    func testPreviewKeepsSelectionOnSavedTheme() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        store.themes.systemColorScheme = .dark
        store.appearance = AppearancePreferences(selectedDarkThemeID: "ember")
        let view = AppearanceSettingsView(store: store.themes)
        XCTAssertEqual(view.selectedTheme.id, "ember")
        store.themes.beginLivePreview(theme: try XCTUnwrap(ThemeCatalog.builtInTheme(id: "daybreak")), useExtendedPalette: true)
        XCTAssertEqual(view.selectedTheme.id, "ember")
        store.themes.endLivePreview()
        store.appearance.mode = .light
        XCTAssertEqual(view.selectedTheme.id, "paper")
    }
}
