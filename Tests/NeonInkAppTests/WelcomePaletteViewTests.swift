import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class WelcomePaletteViewTests: XCTestCase {
    func testPreviewLeavesSystemModeIntactUntilAChoiceIsMade() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        let view = WelcomePaletteView(store: store, selection: .constant(1))
        _ = view.body
        XCTAssertEqual(store.appearance.mode, .system)
        XCTAssertEqual(WelcomePaletteView.themes.map(\.id), ["neon", "aurora", "porcelain", "silver"])

        let original = store.appearance
        XCTAssertEqual(WelcomePaletteView.preview(0, in: store), store.activeThemeSnapshot)
        for (index, theme) in WelcomePaletteView.themes.enumerated() {
            let preview = WelcomePaletteView.preview(index + 1, in: store)
            XCTAssertEqual(preview.theme, theme)
            XCTAssertEqual(preview.colors, ThemeCatalog.resolveColors(for: theme))
            XCTAssertEqual(store.appearance, original)
            XCTAssertNil(store.themes.livePreviewOverride)
        }

        WelcomePaletteView.apply(0, to: store)
        XCTAssertEqual(store.appearance.mode, .system)
        for (index, theme) in WelcomePaletteView.themes.enumerated() {
            WelcomePaletteView.apply(index + 1, to: store)
            XCTAssertEqual(store.activeThemeSnapshot.theme.id, theme.id)
            XCTAssertEqual(store.activeColors, ThemeCatalog.resolveColors(for: theme))
            XCTAssertEqual(persistence.load().appearance, store.appearance)
            XCTAssertNil(store.themes.livePreviewOverride)

            // Current keeps a theme chosen by hand.
            let chosen = store.appearance
            XCTAssertNotEqual(chosen.mode, .system)
            WelcomePaletteView.apply(0, to: store)
            XCTAssertEqual(store.appearance, chosen)
            XCTAssertEqual(persistence.load().appearance, chosen)
        }
    }
}
