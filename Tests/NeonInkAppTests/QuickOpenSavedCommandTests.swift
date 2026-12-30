import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor final class QuickOpenSavedCommandTests: XCTestCase {
    private final class Panel: NSPanel {
        var focused = true
        var presentedSheet: NSWindow?
        override var isKeyWindow: Bool { focused }
        override var attachedSheet: NSWindow? { presentedSheet }
    }

    private var folder = URL(fileURLWithPath: "/")
    private var store: AppStore!

    override func setUp() async throws {
        folder = try makeTempDirectory()
        store = AppStore(persistence: PersistenceStore(fileURL: folder.appendingPathComponent("state.json")), autoLaunchRestore: false)
    }

    override func tearDown() async throws {
        store.shutdownMonitoring()
        store = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func panel() -> Panel {
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        return panel
    }

    private func addFile(_ name: String) -> DocumentID {
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.appendingPathComponent("Notes").path)
        let id = DocumentID(libraryID: library.id, relativePath: name)
        store.libraries = [library]
        store.documentsByLibrary = [library.id: [
            DocumentItem(id: id, title: id.fileName, fileName: id.fileName, relativePath: name, directoryPath: "",
                         format: id.format, fileSize: 0, modifiedAt: nil)
        ]]
        return id
    }

    func testLibraryIsEasyToFindBeforeAnythingIsSaved() {
        let search = QuickOpenStore()
        XCTAssertTrue(search.list(in: store).contains(.savedCommands))
        _ = addFile("Plan.md")
        for query in ["", ">", ">saved commands", "saved commands"] {
            search.query = query
            XCTAssertTrue(search.list(in: store).contains(.savedCommands), query)
        }
        for query in ["Plan", "#", "?"] {
            search.query = query
            XCTAssertFalse(search.list(in: store).contains(.savedCommands), query)
        }
    }

    func testNamesAppearBesideFilesWithoutTakingReturn() throws {
        let file = addFile("Clip.md")
        let clip = try store.savedCommands.save(SavedCommand(name: "Clip to research", input: .dictation, shortcut: .two))
        for number in 1...4 { try store.savedCommands.save(SavedCommand(name: "Clip \(number)", input: .dictation)) }
        let search = QuickOpenStore()
        XCTAssertFalse(search.list(in: store).contains(.savedCommand(clip.id)), "Keep the resting list short.")

        search.query = "clip"
        let mixed = search.list(in: store)
        XCTAssertEqual(mixed.first, .open(file))
        XCTAssertEqual(mixed.move(from: .open(file), by: 1), .savedCommand(clip.id))
        XCTAssertEqual(mixed.sections.first { $0.title == "Saved Commands" }?.commands.count, 3)

        search.query = ">clip"
        XCTAssertEqual(search.list(in: store).sections.first?.commands.count, 5)
        search.query = "to research"
        let named = search.list(in: store)
        XCTAssertNil(named.message)
        XCTAssertEqual(named.first, .savedCommand(clip.id))
        search.query = ">"
        let all = try XCTUnwrap(search.list(in: store).sections.last)
        XCTAssertEqual(all.commands.count, 6)
        XCTAssertEqual(all.commands.last?.id, .savedCommands)
        XCTAssertEqual(all.commands.first?.shortcut, "⌃⌘2")
        XCTAssertEqual(all.commands.first?.spokenShortcut, "Control Command 2")

        search.query = "clip to research"
        search.select(.savedCommand(clip.id))
        try store.savedCommands.delete(id: clip.id)
        search.submit(in: search.list(in: store)) { _ in XCTFail("A deleted command can’t run") }
    }

    func testLiteralNamesBeatSettingsPhrasesAndReturnUsesTheLiveSelection() throws {
        for number in 1...4 { try store.savedCommands.save(SavedCommand(name: "Notes \(number)", input: .dictation)) }
        let exact = try store.savedCommands.save(SavedCommand(name: "Open Notes", input: .dictation))
        let search = QuickOpenStore()
        search.query = "open notes"
        let results = search.list(in: store)
        XCTAssertEqual(results.first, .savedCommand(exact.id))
        search.reconcile(results)
        let next = search.move(by: 1, in: results)
        XCTAssertNotEqual(next, .savedCommand(exact.id))
        var performed: QuickOpenAction?
        search.submit(in: search.list(in: store)) { performed = $0 }
        XCTAssertEqual(performed, try XCTUnwrap(next))
        search.query = ">notes open"
        XCTAssertEqual(search.list(in: store).first, .savedCommand(exact.id))
    }

    func testMissingInputIsExplainedAndNeverPreviewed() throws {
        let commands = try [SavedCommandInput.selection, .note, .feedback, .dictation].map {
            try store.savedCommands.save(SavedCommand(name: "Try \($0.rawValue)", input: $0,
                                                      destination: $0 == .feedback ? .privateDraft : .ask))
        }
        let search = QuickOpenStore()
        search.query = ">"
        let rows = search.list(in: store).sections.flatMap(\.commands)
        let details = commands.map { command in rows.first { $0.id == .savedCommand(command.id) } }
        XCTAssertEqual(details.map { $0?.available }, [false, false, false, true])
        XCTAssertEqual(details.prefix(3).map { $0?.detail },
                       ["Select text in a note first.", "Open a Markdown note first.", "Open a Markdown note first."])
        for input in SavedCommandInput.allCases { XCTAssertNil(store.savedCommandPreview(input)) }
    }

    func testCompositionFollowsInputThenFormat() {
        XCTAssertEqual(SavedCommand(input: .dictation, format: .checklist).composition, .memo)
        XCTAssertEqual(SavedCommand(input: .note, format: .checklist).composition, .checklist)
        XCTAssertEqual(SavedCommand(input: .feedback, format: .followUp).composition, .rewrite)
        XCTAssertEqual(SavedCommand(format: .quote).composition, .rewrite)
    }

    func testShortcutsRunOnceAndOnlyInTheMainReader() throws {
        let command = try store.savedCommands.save(SavedCommand(name: "Dictate", input: .dictation, shortcut: .one))
        XCTAssertFalse(store.runSavedCommand(command.id), "There’s no reader window.")
        let window = panel()
        store.itemReaderWindow = window
        window.focused = false
        XCTAssertFalse(store.runSavedCommand(command.id))
        window.focused = true
        window.presentedSheet = panel()
        XCTAssertFalse(store.runSavedCommand(command.id))
        store.manageSavedCommands()
        XCTAssertFalse(store.isQuickOpenPresented)
        window.presentedSheet = nil
        store.showsTagBrowser = true
        XCTAssertFalse(store.runSavedCommand(command.id))
        store.showsTagBrowser = false
        XCTAssertFalse(store.runSavedCommand(UUID()))
        XCTAssertNil(store.takeSavedCommandRequest())

        XCTAssertTrue(store.runSavedCommand(command.id))
        XCTAssertTrue(store.isQuickOpenPresented)
        XCTAssertFalse(store.runSavedCommand(command.id), "Quick Open is already showing.")
        XCTAssertEqual(store.takeSavedCommandRequest(), .run(command.id))
        XCTAssertNil(store.takeSavedCommandRequest())

        store.isQuickOpenPresented = false
        store.manageSavedCommands()
        XCTAssertEqual(store.savedCommandRequest, .manage)
        store.isQuickOpenPresented = false
        store.quickOpen()
        XCTAssertNil(store.takeSavedCommandRequest(), "A new Quick Open starts with search.")
    }

    func testMenuRejectsStaleBindingsVoiceOverAndKeyRepeats() throws {
        let window = panel()
        defer { window.close() }
        store.itemReaderWindow = window
        var first = try store.savedCommands.save(SavedCommand(name: "First", input: .dictation, shortcut: .one))
        first.shortcut = .two
        try store.savedCommands.save(first)
        let second = try store.savedCommands.save(SavedCommand(name: "Second", input: .dictation, shortcut: .one))
        let key = try makeKeyEvent(keyCode: 18, characters: "1", modifiers: [.control, .command])
        let voiceOver = try makeKeyEvent(keyCode: 18, characters: "1", modifiers: [.control, .option, .command])
        let repeated = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .command],
                                                      timestamp: 0, windowNumber: 0, context: nil, characters: "1",
                                                      charactersIgnoringModifiers: "1", isARepeat: true, keyCode: 18))
        XCTAssertFalse(store.runSavedCommand(first.id, shortcut: .one))
        XCTAssertFalse(store.runSavedCommand(first.id, event: key))
        XCTAssertFalse(store.runSavedCommand(second.id, event: voiceOver))
        XCTAssertFalse(store.runSavedCommand(second.id, event: repeated))
        XCTAssertNil(store.savedCommandRequest)
        XCTAssertTrue(store.runSavedCommand(second.id, shortcut: .one, event: key))
        XCTAssertEqual(store.takeSavedCommandRequest(), .run(second.id))
    }

    func testMountedSheetConsumesTheRequest() async throws {
        let command = try store.savedCommands.save(SavedCommand(name: "Dictate", input: .dictation))
        for request in [SavedCommandRequest.manage, .run(command.id), .run(UUID())] {
            store.savedCommandRequest = request
            store.isQuickOpenPresented = true
            let window = hiddenWindow(QuickOpenSheet(store: store, width: 700, settings: { _ in }, focusSearch: {}),
                                      size: CGSize(width: 700, height: 600))
            defer { window.contentView = nil; window.close() }
            try await waitFor { store.savedCommandRequest == nil }
            XCTAssertTrue(store.isQuickOpenPresented)
        }
    }

    func testBackReturnsToWhereTheCommandStarted() {
        let command = SavedCommand(name: "Clip")
        let search = QuickOpenStore()
        search.show(.savedCommands)
        search.show(.savedCommand(command))
        XCTAssertTrue(search.goBack())
        XCTAssertEqual(search.route, .savedCommands)
        XCTAssertTrue(search.goBack())
        XCTAssertEqual(search.route, .search)
        XCTAssertEqual(search.selection, .savedCommands)
        search.show(.savedCommand(command))
        XCTAssertTrue(search.goBack())
        XCTAssertEqual(search.selection, .savedCommand(command.id))
        search.show(.savedCommand(command), returning: false)
        XCTAssertFalse(search.goBack(), "Back closes a command opened from the menu.")
    }

    func testSelectionAndReadingSetupUseTheLiveReaderAcrossDismissal() async throws {
        let root = folder.appendingPathComponent("Notes")
        _ = try writeUTF8("Read this passage.", to: "Plan.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        store.libraries = [library]
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let window = hiddenWindow(ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
            .environment(AppSceneCoordinator()), size: CGSize(width: 900, height: 640))
        defer { window.contentView = nil; window.close() }
        store.openDocument(id)
        await flushDocumentWork(store)
        try await waitFor { store.sourceEditor.readingPosition.view != nil && store.canStartReadingSetup }
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        view.setSelectedRange(NSRange(location: 5, length: 4))
        let clip = try store.savedCommands.save(SavedCommand(name: "Clip"))
        let search = QuickOpenStore()
        search.query = ">clip"
        XCTAssertEqual(store.savedCommandPreview(.selection), "this")
        XCTAssertEqual(search.list(in: store).sections.first?.commands.first?.available, true)
        XCTAssertEqual(search.list(in: store).first, .savedCommand(clip.id))

        store.isQuickOpenPresented = true
        store.readingAfterQuickOpen = SavedCommand(name: "Read", input: .reading, format: .reading, destination: .privateDraft)
        XCTAssertNil(store.startReadingAfterQuickOpen())
        XCTAssertNil(store.themes.readingSession)
        store.isQuickOpenPresented = false
        let task = try XCTUnwrap(store.startReadingAfterQuickOpen())
        XCTAssertNil(store.startReadingAfterQuickOpen())
        let started = await task.value
        XCTAssertTrue(started)
        XCTAssertEqual(store.themes.readingSession?.documentID, id)
        XCTAssertEqual(store.themes.readingSession?.name, "Read")
    }
}
