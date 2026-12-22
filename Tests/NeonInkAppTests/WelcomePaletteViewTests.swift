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

        WelcomePaletteView.apply(0, to: store)
        XCTAssertEqual(store.appearance.mode, .system)
        for (index, theme) in WelcomePaletteView.themes.enumerated() {
            WelcomePaletteView.apply(index + 1, to: store)
            XCTAssertEqual(store.activeThemeSnapshot.theme.id, theme.id)
            XCTAssertEqual(store.activeColors, ThemeCatalog.resolveColors(for: theme))
            XCTAssertEqual(persistence.load().appearance, store.appearance)
            XCTAssertNil(store.livePreviewOverride)
        }
    }
}
