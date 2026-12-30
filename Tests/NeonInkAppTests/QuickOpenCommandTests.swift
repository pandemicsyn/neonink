@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor final class QuickOpenCommandTests: XCTestCase {
    private func commands(_ text: String) -> [QuickOpenAction] {
        QuickOpenQuery(text).commands(appearance: .default, current: AppearancePreferences.default.snapshot(for: .light),
                                      canCreate: true, canSearch: true, hasDocument: true, writingDetail: { "Paused" }).map(\.id)
    }

    func testEverySettingsDestinationAndConversationalQueries() {
        for tab in NeonInkSettingsTab.allCases {
            XCTAssertTrue(commands(">open \(tab.title) settings").contains(.settings(tab)))
        }
        XCTAssertEqual(commands("where do I change dictation?"), [.settings(.suggestions)])
        XCTAssertEqual(commands(">settings").first, .settings(nil))
        XCTAssertEqual(commands("set text to 20 pt"), [.preview(.size(20))])
        XCTAssertEqual(commands(">font size 19pt"), [.preview(.size(19))])
        XCTAssertFalse(commands("set text to 25 pt").contains(.preview(.size(25))))
        XCTAssertEqual(commands("switch to Midnight theme"), [.preview(.theme(AppearancePreferences.default.resolvedTheme(for: .dark)))])
    }

    func testCaretMustBeAtEndOfLiveField() {
        let query = "📝 Plan"
        let end = query.utf16.count
        XCTAssertTrue(QuickOpenSheet.canShowActions(query: query, text: query, selection: NSRange(location: end, length: 0)))
        XCTAssertFalse(QuickOpenSheet.canShowActions(query: query, text: query, selection: NSRange(location: 2, length: 0)))
        XCTAssertFalse(QuickOpenSheet.canShowActions(query: query, text: query, selection: NSRange(location: 0, length: end)))
        XCTAssertFalse(QuickOpenSheet.canShowActions(query: "", text: query, selection: NSRange(location: end, length: 0)))
    }

    func testPreviewRestoresPriorOverrideAndPersistsOnlyOnApply() {
        let store = AppearanceStore()
        let original = store.appearance
        var saves = 0
        store.saveImmediately = { saves += 1 }
        let preview = QuickOpenPreview()
        let dark = original.resolvedTheme(for: .dark)
        preview.show(.theme(dark), in: store)
        XCTAssertEqual(store.activeThemeSnapshot.theme, dark)
        XCTAssertEqual(store.appearance, original)
        preview.cancel(in: store)
        XCTAssertNil(store.livePreviewOverride)
        store.beginLivePreview(theme: dark, useExtendedPalette: false)
        let prior = store.activeThemeSnapshot
        preview.show(.size(21), in: store)
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, 21)
        XCTAssertEqual(store.appearance, original)
        preview.cancel(in: store)
        XCTAssertEqual(store.livePreviewOverride, prior)
        XCTAssertEqual(saves, 0)
        preview.show(.size(22), in: store)
        store.endLivePreview()
        preview.cancel(in: store)
        XCTAssertNil(store.livePreviewOverride, "A newer Settings decision wins")
        preview.show(.size(21), in: store)
        preview.apply(.size(21), in: store)
        preview.cancel(in: store)
        XCTAssertEqual(store.appearance.typography.fontSize, 21)
        XCTAssertNil(store.livePreviewOverride)
        preview.show(.theme(dark), in: store)
        preview.apply(.theme(dark), in: store)
        XCTAssertEqual(store.activeThemeSnapshot.theme, dark)
        XCTAssertNil(store.livePreviewOverride)
        XCTAssertEqual(saves, 2)
    }

    func testChangingTypographyInSettingsDoesNotStrandQuickOpenPreview() {
        let store = AppearanceStore()
        let preview = QuickOpenPreview()
        let dark = store.appearance.resolvedTheme(for: .dark)
        preview.show(.theme(dark), in: store)
        _ = store.updateTypography { $0.fontSize = 23 }
        preview.cancel(in: store)
        XCTAssertNil(store.livePreviewOverride)
        XCTAssertEqual(store.currentTypography.fontSize, 23)
        preview.show(.theme(dark), in: store)
        _ = store.updateTypography { $0.fontSize = 24 }
        preview.apply(.theme(dark), in: store)
        XCTAssertNil(store.livePreviewOverride)
        XCTAssertEqual(store.appearance.mode, .dark)
        XCTAssertEqual(store.currentTypography.fontSize, 24)

        store.beginLivePreview(theme: dark, useExtendedPalette: false)
        preview.show(.size(21), in: store)
        _ = store.updateTypography { $0.fontSize = 17 }
        preview.cancel(in: store)
        XCTAssertEqual(store.livePreviewOverride?.typography.fontSize, 17)
        preview.show(.size(19), in: store)
        store.endLivePreview()
        preview.apply(.size(19), in: store)
        XCTAssertNil(store.livePreviewOverride)
        XCTAssertEqual(store.currentTypography.fontSize, 19)
    }

    func testFileFirstCommandFilterAndRevokedTarget() throws {
        let folder = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = AppStore(persistence: PersistenceStore(fileURL: folder.appendingPathComponent("state.json")), autoLaunchRestore: false)
        let search = QuickOpenStore()
        XCTAssertEqual(search.list(in: store).first, .chooseFolder)
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        store.libraries = [library]
        let id = DocumentID(libraryID: library.id, relativePath: "A + B/Settings.md")
        let file = DocumentItem(id: id, title: "Settings", fileName: id.fileName, relativePath: id.relativePath,
                                directoryPath: id.directoryPath, format: id.format, fileSize: 0, modifiedAt: nil)
        store.documentsByLibrary = [library.id: [file]]
        store.currentDocumentID = id
        let recent = search.list(in: store)
        XCTAssertEqual(recent.sections.first?.title, "Recent")
        XCTAssertEqual(recent.first, .open(id))
        XCTAssertEqual(recent.sections.flatMap(\.files).map(\.id), [id])
        search.query = "Settings"
        let list = search.list(in: store)
        XCTAssertEqual(list.first, .open(id))
        XCTAssertEqual(list.move(from: list.first, by: 1), .settings(nil))
        XCTAssertTrue(list.contains(.searchText("Settings")))
        search.reconcile(list)
        XCTAssertEqual(search.selection, .open(id))
        let noFile = QuickOpenList(sections: list.sections.filter { $0.files.isEmpty })
        search.reconcile(noFile)
        XCTAssertEqual(search.selection, noFile.first)
        search.reconcile(list)
        XCTAssertEqual(search.selection, .open(id), "Prefer the file when the inventory arrives.")
        search.move(by: 1, in: list)
        search.reconcile(list)
        XCTAssertEqual(search.selection, .settings(nil), "Keep an explicit choice.")
        search.query = ">settings"
        XCTAssertEqual(search.list(in: store).first, .settings(nil))
        XCTAssertFalse(search.list(in: store).contains(.open(id)))
        search.query = "Settings"
        search.route = .actions(id)
        XCTAssertNil(search.list(in: store).first, "The file panel owns Return while visible.")
        store.offlineLibraryIDs = [library.id]
        let removed = search.list(in: store)
        XCTAssertNil(removed.first)
        XCTAssertFalse(removed.contains(.open(id)))
        search.route = .search
        XCTAssertFalse(search.list(in: store).contains(.open(id)))
    }

    func testDuplicateHeadingActionsKeepTheDocumentAndOccurrence() {
        let id = DocumentID(libraryID: UUID(), relativePath: "Plan.md")
        let headings = [0, 1].map { OutlineHeading(index: $0, level: 2, title: "Tasks", slug: "tasks", headingPath: ["Phase \($0)", "Tasks"]) }
        let rows = QuickOpenQuery("#task").headings(in: id, outline: headings)
        XCTAssertEqual(rows.map(\.id), headings.map { .heading(id, $0) })
        XCTAssertEqual(rows.map(\.detail), ["Phase 0", "Phase 1"])
    }

    func testSettingNamesStayDistinctAndArrowNavigationCrossesSections() throws {
        let folder = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = AppStore(persistence: PersistenceStore(fileURL: folder.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let search = QuickOpenStore()
        store.libraries = [LibraryRecord(displayName: "Journal", rootPath: folder.path)]
        search.query = ">settings"
        let settings = search.list(in: store)
        XCTAssertEqual(settings.sections.map(\.title), ["Settings"])
        XCTAssertEqual(settings.sections[0].commands.dropFirst().map(\.title), NeonInkSettingsTab.allCases.map(\.title))
        search.query = "set text to 20 pt"
        let list = search.list(in: store)
        XCTAssertNil(list.message)
        XCTAssertEqual(list.first, .preview(.size(20)))
        search.selection = list.first
        XCTAssertEqual(search.move(by: 1, in: list), .searchText("set text to 20 pt"))
        XCTAssertEqual(search.move(by: -1, in: list), .preview(.size(20)))
        search.query = ">settings"
        search.submit(in: search.list(in: store)) { _ in XCTFail("A stale preview cannot run a different command") }
    }
}
