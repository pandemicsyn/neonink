import AppKit
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class QuickOpenReadingTests: XCTestCase, AppStoreFactoryTestSupport {
    private let note = DocumentID(libraryID: UUID(), relativePath: "Plan.md")

    private func session(_ setup: SavedReadingSetup = SavedReadingSetup()) -> QuickOpenReadingSession {
        QuickOpenReadingSession(name: "Settle in to read", documentID: note, setup: setup)
    }

    private var command: SavedCommand {
        SavedCommand(name: "Settle in to read", input: .reading, format: .reading)
    }

    // MARK: - Appearance

    func testSetupStaysOutOfPreferencesAndOtherWindows() {
        let store = AppearanceStore()
        store.systemColorScheme = .dark
        var saves = 0, renders = 0
        store.saveImmediately = { saves += 1 }
        store.reRenderPreservingAnchor = { renders += 1 }
        let original = store.appearance
        let usual = store.activeThemeSnapshot
        store.readingSession = session()
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "parchment")
        XCTAssertEqual(store.effectiveAppearance, .light)
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, 20)
        XCTAssertEqual(store.activeThemeSnapshot.typography.typeface, .newYorkSerif)
        XCTAssertEqual(store.activeThemeSnapshot.typography.measure, original.typography.measure)
        XCTAssertEqual(store.usualThemeSnapshot, usual)
        XCTAssertEqual(store.usualColorScheme, .dark)
        // macOS changing appearance must not redraw a fixed reading theme.
        store.updateSystemColorScheme(.light)
        XCTAssertEqual(renders, 0)
        store.updateSystemColorScheme(.dark)
        store.readingSession = nil
        XCTAssertEqual(store.activeThemeSnapshot, usual)
        XCTAssertEqual(store.appearance, original)
        XCTAssertEqual(saves, 0)
    }

    func testDirectChoicesReplaceOnlyTheMatchingPart() {
        let store = AppearanceStore()
        var saves = 0
        store.saveImmediately = { saves += 1 }
        store.readingSession = session()
        store.updateTypography { $0.lineSpacingMultiple = 1.8 }
        XCTAssertEqual(store.activeThemeSnapshot.typography.lineSpacingMultiple, 1.8)
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, 20)
        // The saved size is already 16, but choosing it must still show 16.
        XCTAssertEqual(saves, 1)
        XCTAssertTrue(store.updateTypography { $0.fontSize = 16 })
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, 16)
        XCTAssertEqual(store.activeThemeSnapshot.typography.typeface, .newYorkSerif)
        XCTAssertEqual(saves, 1, "Nothing new to save")
        XCTAssertFalse(store.updateTypography { $0.fontSize = 16 })
        store.selectTheme(id: "midnight", for: .dark)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, store.appearance.selectedDarkThemeID)
        XCTAssertEqual(store.effectiveAppearance, .dark)
        XCTAssertNotNil(store.readingSession)
    }

    func testChoosingTheCurrentModeStillReplacesTheReadingTheme() {
        let store = AppearanceStore()
        store.setAppearanceMode(.dark)
        store.readingSession = session()
        XCTAssertEqual(store.effectiveAppearance, .light)
        store.setAppearanceMode(.dark)
        XCTAssertEqual(store.effectiveAppearance, .dark)
    }

    func testQuickOpenPreviewWorksOverTheSetup() {
        let store = AppearanceStore()
        let usual = store.usualThemeSnapshot
        store.readingSession = session()
        let reading = store.activeThemeSnapshot
        let commands = QuickOpenQuery(">text size").commands(appearance: store.appearance, current: reading, canCreate: true,
                                                             canSearch: true, hasDocument: true, writingDetail: { "" })
        XCTAssertEqual(commands.first?.id, .preview(.size(20)))
        XCTAssertEqual(commands.first?.shortcut, "20 pt")
        let preview = QuickOpenPreview()
        let theme = store.appearance.resolvedTheme(for: usual.theme.appearance == .dark ? .light : .dark)
        preview.show(.theme(theme), in: store)
        XCTAssertEqual(store.appliedThemeDescription, "Previewing \(theme.name)")
        XCTAssertEqual(store.activeThemeSnapshot.typography, reading.typography)
        XCTAssertEqual(store.usualThemeSnapshot, usual)
        preview.cancel(in: store)
        XCTAssertEqual(store.activeThemeSnapshot, reading)
        preview.show(.size(16), in: store)
        XCTAssertEqual(store.usualThemeSnapshot, usual)
        preview.apply(.size(16), in: store)
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, 16)
        XCTAssertNil(store.livePreviewOverride)
    }

    func testDeletedCustomThemeFallsBackAndRedraws() {
        let store = AppearanceStore()
        let custom = store.duplicateTheme(store.appearance.resolvedTheme(for: .dark))
        store.readingSession = session(SavedReadingSetup(fontSize: 90, themeID: custom.id))
        XCTAssertEqual(store.activeThemeSnapshot.theme, store.appearance.customThemes.first)
        XCTAssertEqual(store.activeThemeSnapshot.typography.fontSize, ReadingTypographySettings.fontSizeRange.upperBound)
        var renders = 0
        store.reRenderPreservingAnchor = { renders += 1 }
        store.deleteCustomTheme(id: custom.id)
        XCTAssertEqual(store.activeThemeSnapshot.theme.id, "parchment")
        XCTAssertEqual(renders, 1)
    }

    // MARK: - Sidebars

    func testSidebarsReturnToTheUsualView() {
        var columns = ReadingColumns()
        columns.visibility = .doubleColumn
        columns.read(sidebar: false)
        columns.update { $0.reserveInspectorSpace(false) }
        XCTAssertEqual(columns.visibility, .doubleColumn)
        columns.visibility = .all
        XCTAssertEqual(columns.usual.visibility, .doubleColumn)
        columns.read(sidebar: nil)
        XCTAssertEqual(columns.visibility, .doubleColumn)
        columns.read(sidebar: true)
        XCTAssertEqual(columns.visibility, .all)
        columns.read(sidebar: nil)
        XCTAssertEqual(columns.visibility, .doubleColumn)

        columns.visibility = .detailOnly
        columns.read(sidebar: true)
        XCTAssertEqual(columns.visibility, .all)
        columns.read(sidebar: nil)
        XCTAssertEqual(columns.visibility, .detailOnly)
    }

    func testHiddenSidebarKeepsRoomForResearchUntilItCloses() {
        var columns = ReadingColumns()
        columns.visibility = .all
        columns.update { $0.reserveResearchSpace(true) }
        columns.read(sidebar: false)
        columns.update { $0.reserveInspectorSpace(false) }
        XCTAssertEqual(columns.visibility, .detailOnly)
        columns.update { $0.reserveResearchSpace(false) }
        XCTAssertEqual(columns.visibility, .doubleColumn)
        columns.read(sidebar: nil)
        XCTAssertEqual(columns.visibility, .all)
    }

    func testResearchReservationSurvivesEndingTheSession() {
        var columns = ReadingColumns()
        columns.visibility = .all
        columns.read(sidebar: true)
        columns.update { $0.reserveResearchSpace(true) }
        XCTAssertEqual(columns.visibility, .detailOnly)
        columns.read(sidebar: nil)
        XCTAssertEqual(columns.visibility, .detailOnly)
        // A new setup keeps the space, then shows its sidebar when Research closes.
        columns.read(sidebar: true)
        XCTAssertEqual(columns.visibility, .detailOnly)
        columns.update { $0.reserveResearchSpace(false) }
        XCTAssertEqual(columns.visibility, .all)
        columns.read(sidebar: nil)
        XCTAssertEqual(columns.visibility, .all)
    }

    func testHideSidebarAfterManuallyReopeningItDuringResearch() {
        var columns = ReadingColumns()
        columns.update { $0.reserveResearchSpace(true) }
        columns.visibility = .all
        columns.read(sidebar: false)
        columns.update { $0.reserveInspectorSpace(false) }
        XCTAssertEqual(columns.visibility, .detailOnly)
        columns.update { $0.reserveResearchSpace(false) }
        XCTAssertEqual(columns.visibility, .doubleColumn)
        columns.read(sidebar: nil)
        XCTAssertEqual(columns.visibility, .all)
    }

    // MARK: - Reader

    private struct Workspace {
        let store: AppStore
        let persistence: PersistenceStore
        let window: NSWindow
        let id: DocumentID
        let url: URL
    }

    private func withLiveNote(_ check: @MainActor (Workspace) async throws -> Void) async throws {
        let folder = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Notes", isDirectory: true)
        let url = try writeUTF8("# Plan\n\nMeet at dawn.\n", to: "Plan.md", in: root)
        try writeUTF8("# Other\n", to: "Other.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let (store, persistence, _) = try makeStore(appSupportDir: folder, libraries: [library])
        // App startup enables autosave. A bare test store otherwise keeps a
        // private recovery copy without updating the note the reader opens.
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        let window = hiddenWindow(
            ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()).environment(AppSceneCoordinator()),
            size: CGSize(width: 900, height: 640)
        )
        defer { window.contentView = nil; window.close() }
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        store.openDocument(id)
        await flushDocumentWork(store)
        try await waitFor({ store.sourceEditor.mode == .live && store.canStartReadingSetup }, message: "Live didn’t open")
        try await check(Workspace(store: store, persistence: persistence, window: window, id: id, url: url))
        _ = await store.sourceEditor.flushPendingDraft()
    }

    private func probe(in workspace: Workspace) async throws -> ReadingWindow.Probe {
        var found: ReadingWindow.Probe?
        try await waitFor({
            guard let content = workspace.window.contentView else { return false }
            content.layoutSubtreeIfNeeded()
            found = firstSubview(of: ReadingWindow.Probe.self, in: content)
            return found?.window != nil
        }, message: "The reading footer didn’t appear")
        return try XCTUnwrap(found)
    }

    func testReadingShowsTheReaderAndEscapeRestoresLiveWithNewText() async throws {
        try await withLiveNote { workspace in
            let store = workspace.store
            let usual = store.activeThemeSnapshot
            let appearance = store.appearance
            store.sourceEditor.text = "# Plan\n\nMeet at dusk.\n"
            let started = await store.startReadingSetup(command).value
            XCTAssertTrue(started)
            XCTAssertEqual(store.sourceEditor.mode, .read)
            XCTAssertEqual(store.activeThemeSnapshot.theme.id, "parchment")
            await flushDocumentWork(store)
            try await waitFor({ store.renderedDocument?.attributedString.string.contains("Meet at dusk.") == true },
                              message: "The reader didn’t show the latest text")
            XCTAssertEqual(try String(contentsOf: workspace.url, encoding: .utf8), "# Plan\n\nMeet at dusk.\n")

            // Quitting now must bring back Live and the usual appearance.
            store.saveImmediately()
            let saved = workspace.persistence.load()
            XCTAssertEqual(saved.currentMarkdownMode, "live")
            XCTAssertEqual(saved.appearance, appearance)
            XCTAssertEqual(store.navigationEntry(workspace.id).mode, .live)

            // A second setup keeps the first record of the usual view.
            let again = await store.startReadingSetup(command).value
            XCTAssertTrue(again)
            XCTAssertEqual(store.themes.readingSession?.usualMode, .live)

            let probe = try await probe(in: workspace)
            let modified = try makeKeyEvent(keyCode: 53, characters: "\u{1b}", modifiers: .command)
            XCTAssertFalse(probe.handle(modified, in: workspace.window))
            workspace.window.makeFirstResponder(nil)
            XCTAssertTrue(try probe.handle(makeKeyEvent(keyCode: 53, characters: "\u{1b}"), in: workspace.window))
            XCTAssertNil(store.themes.readingSession)
            XCTAssertEqual(store.activeThemeSnapshot, usual)
            try await waitFor({ store.sourceEditor.mode == .live }, message: "Live didn’t return")
            XCTAssertEqual(store.sourceEditor.text, "# Plan\n\nMeet at dusk.\n")
        }
    }

    func testEscapeLeavesTextFieldsFindAndCoveredReadersAlone() async throws {
        try await withLiveNote { workspace in
            let store = workspace.store, window = workspace.window
            let started = await store.startReadingSetup(command).value
            XCTAssertTrue(started)
            window.makeFirstResponder(nil)
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .end)

            store.beginAsk("")
            store.askSession?.surface = .beside
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .pass)
            store.endAsk()
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .end)

            // Host the field alongside the SwiftUI reader, outside its view hierarchy.
            let reader = try XCTUnwrap(window.contentView)
            let container = NSView(frame: reader.frame)
            window.contentView = container
            container.addSubview(reader)
            let field = NSTextView(frame: CGRect(x: 0, y: 0, width: 80, height: 20))
            container.addSubview(field)
            XCTAssertTrue(window.makeFirstResponder(field))
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .pass)
            field.isEditable = false
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .end)
            window.makeFirstResponder(nil)
            field.removeFromSuperview()

            store.find.isPresented = true
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .closeFind)
            store.find.close()
            store.isPresentingWhatsNew = true
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .pass)
            XCTAssertFalse(store.canStartReadingSetup)
            store.isPresentingWhatsNew = false
            XCTAssertEqual(ReadingWindow.escape(in: store, window: window), .end)
            store.endReadingSetup()
            try await waitFor { store.sourceEditor.mode == .live }
        }
    }

    func testChoosingAnEditorEndsReadingAndKeepsThatChoice() async throws {
        try await withLiveNote { workspace in
            let store = workspace.store
            let started = await store.startReadingSetup(command).value
            XCTAssertTrue(started)
            _ = try await probe(in: workspace)
            store.sourceEditor.selectMode(.source)
            try await waitFor { store.themes.readingSession == nil && store.sourceEditor.isEditing }
            XCTAssertEqual(store.sourceEditor.mode, .source)
        }
    }

    func testOpeningAnotherNoteEndsReadingAndBackRemembersLive() async throws {
        try await withLiveNote { workspace in
            let store = workspace.store
            let started = await store.startReadingSetup(command).value
            XCTAssertTrue(started)
            store.openDocument(DocumentID(libraryID: workspace.id.libraryID, relativePath: "Other.md"))
            try await waitFor { store.loadedDocument?.id.relativePath == "Other.md" }
            XCTAssertNil(store.themes.readingSession)
            try await waitFor({ store.sourceEditor.mode == .live }, message: "The next note opens as usual")
            store.goBack()
            try await waitFor({ store.loadedDocument?.id == workspace.id && store.sourceEditor.mode == .live },
                              message: "Back should return to Live")
        }
    }

    func testClosingTheWindowEndsReading() async throws {
        try await withLiveNote { workspace in
            let store = workspace.store
            let started = await store.startReadingSetup(command).value
            XCTAssertTrue(started)
            _ = try await probe(in: workspace)
            NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: workspace.window)
            try await waitFor { store.themes.readingSession == nil && store.sourceEditor.mode == .live }
        }
    }

    func testOnlyAReadyMarkdownNoteCanStart() async throws {
        let folder = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (empty, _, _) = try makeStore(appSupportDir: folder)
        XCTAssertFalse(empty.canStartReadingSetup)
        let withoutNote = await empty.startReadingSetup(command).value
        XCTAssertFalse(withoutNote)
        try await withLiveNote { workspace in
            let store = workspace.store
            let wrongKind = await store.startReadingSetup(SavedCommand(name: "Clip")).value
            XCTAssertFalse(wrongKind)
            store.isDistractionFree = true
            XCTAssertFalse(store.canStartReadingSetup)
            store.isDistractionFree = false
            XCTAssertTrue(store.canStartReadingSetup)
            XCTAssertEqual(store.sourceEditor.mode, .live)
            XCTAssertNil(store.themes.readingSession)
        }
    }
}
