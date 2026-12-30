import AppKit
import Darwin
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class QuickOpenSavedWriteTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private struct Fixture {
        let store: AppStore
        let id: DocumentID
        let url: URL
        let library: LibraryRecord
        let command: SavedCommand
        let commandsURL: URL

        @MainActor var pin: SavedCommandDestination? { store.savedCommands.commands.first { $0.id == command.id }?.destination }
        @MainActor var session: MarkdownEditorSession { store.sourceEditor.session }

        /// The pinned file number, checked against the file on disk.
        @MainActor func pinsCurrentFile() -> Bool {
            guard case .chosen(id, _, let number) = pin else { return false }
            return number == LibraryFileSystem.fileIdentity(of: url)?.fileNumber
        }
    }

    private func fixture(_ text: String = "First\n") async throws -> Fixture {
        let space = try makeEditorScratchWorkspace(prefix: "SavedWrites", libraryName: "Field Notes", bindRoot: true)
        let id = DocumentID(libraryID: space.library.id, relativePath: "Trips/Research.md")
        let url = try writeUTF8(text, to: id.relativePath, in: space.libraryURL)
        let support = space.stateURL.deletingLastPathComponent()
        let store = try makeStore(appSupportDir: support, libraries: [space.library]).store
        let library = try XCTUnwrap(store.library(for: id.libraryID))
        try await scan(store, library)
        let destination = try XCTUnwrap(store.savedCommandDestination(for: id))
        let command = try store.savedCommands.save(SavedCommand(name: "Clip", destination: destination))
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        return Fixture(store: store, id: id, url: url, library: library, command: command,
                       commandsURL: support.appendingPathComponent("saved-commands.json"))
    }

    private func mount(_ store: AppStore) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        window.layoutIfNeeded()
        return window
    }

    private func open(_ f: Fixture, in window: NSWindow) async throws -> MarkdownSourceTextView {
        await openFromStore(f.id, in: f.store)
        let ready = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return f.store.sourceEditor.readingPosition.view != nil
        }
        XCTAssertTrue(ready)
        return try XCTUnwrap(f.store.sourceEditor.readingPosition.view)
    }

    private func save(_ f: Fixture, line: UInt = #line) async {
        let outcome = await f.session.save()
        guard case .saved = outcome else { return XCTFail("\(outcome)", line: line) }
    }

    func testPinFollowsAppendsAutosaveUndoAndLaterEdits() async throws {
        let f = try await fixture()
        defer { f.store.shutdownMonitoring() }
        let window = mount(f.store)
        defer { window.contentView = nil }
        let original = try XCTUnwrap(f.pin)
        let view = try await open(f, in: window)
        for words in ["One", "Two"] {
            let destination = try await CommandDestination.preview(f.id, in: f.store)
            try await destination.append(words, in: f.store)
            await f.session.flushAutosave()
            XCTAssertTrue(f.pinsCurrentFile())
            try await scan(f.store, f.library)
            XCTAssertTrue(try f.store.matchesSavedDestination(XCTUnwrap(f.pin)))
        }
        XCTAssertNotEqual(f.pin, original)
        XCTAssertFalse(f.store.matchesSavedDestination(original))
        let appended = view.string
        view.undoManager?.undo()
        XCTAssertNotEqual(view.string, appended)
        await f.session.flushAutosave()
        XCTAssertEqual(try String(contentsOf: f.url, encoding: .utf8), view.string)
        XCTAssertTrue(f.pinsCurrentFile())
        XCTAssertTrue(view.insertPlainLFText("Later ", replacing: NSRange(location: 0, length: 0)))
        await f.session.flushAutosave()
        XCTAssertTrue(f.pinsCurrentFile())
        // The new pin survives a relaunch.
        f.store.savedCommands.reload()
        XCTAssertNil(f.store.savedCommands.loadError)
        XCTAssertTrue(f.pinsCurrentFile())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.library.rootPath), ["Trips"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.url.deletingLastPathComponent().path), ["Research.md"])
    }

    func testPinFollowsASaveWithNewerEditsWaiting() async throws {
        let f = try await fixture()
        defer { f.store.shutdownMonitoring() }
        let window = mount(f.store)
        defer { window.contentView = nil }
        let view = try await open(f, in: window)
        XCTAssertTrue(view.insertPlainLFText("Saved ", replacing: NSRange(location: 0, length: 0)))
        // Hold the write open so the next words arrive while it's in flight.
        let root = try XCTUnwrap(f.library.rootIdentity).filesystemIdentity
        let lock = try LibraryMutationLock.acquire(root: root, stateURL: f.store.persistence.fileURL, exclusive: true, timeout: 5)
        let saving = Task { await f.session.save() }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(f.session.saveState.isSaving)
        XCTAssertTrue(view.insertPlainLFText("Newer ", replacing: NSRange(location: 0, length: 0)))
        Darwin.close(lock)
        guard case .saved = await saving.value else { return XCTFail("Save failed") }
        XCTAssertTrue(f.session.hasUnsavedChanges)
        XCTAssertEqual(view.string, "Newer Saved First\n")
        XCTAssertEqual(try String(contentsOf: f.url, encoding: .utf8), "Saved First\n")
        XCTAssertTrue(f.pinsCurrentFile())
        await f.session.flushAutosave()
        XCTAssertEqual(try String(contentsOf: f.url, encoding: .utf8), "Newer Saved First\n")
        XCTAssertTrue(f.pinsCurrentFile())
    }

    private func agentSave(_ f: Fixture, path: String? = nil) throws {
        let library = f.library
        _ = try MCPWriteService.apply(
            library: library, path: path ?? f.id.relativePath, expectedRevision: sha256("First\n"),
            content: "Agent\n", sectionID: "intro", preview: false, stateURL: f.store.persistence.fileURL,
            resolveSection: { data, _ in 0..<data.count }, reauthorize: { library }
        )
    }

    func testCatalogFollowsAgentAndCoalescedNonEditorSaves() async throws {
        let f = try await fixture()
        defer { f.store.shutdownMonitoring() }
        let library = f.library
        try agentSave(f)
        _ = try HumanMarkdownSaveService.save(
            library: library, path: f.id.relativePath, expectedRevision: sha256("Agent\n"),
            data: Data("Repaired\n".utf8), stateURL: f.store.persistence.fileURL, reauthorize: { library }
        )
        XCTAssertEqual(f.pin, f.command.destination)
        try await scan(f.store, library)
        XCTAssertTrue(f.pinsCurrentFile())
        f.store.savedCommands.reload()
        XCTAssertTrue(try f.store.matchesSavedDestination(XCTUnwrap(f.pin)))
    }

    func testCatalogRejectsAgentSaveAtAnotherPathEvenAfterMoveBack() async throws {
        let f = try await fixture()
        defer { f.store.shutdownMonitoring() }
        let moved = f.url.deletingLastPathComponent().appendingPathComponent("Moved.md")
        try FileManager.default.moveItem(at: f.url, to: moved)
        try agentSave(f, path: "Trips/Moved.md")
        try FileManager.default.moveItem(at: moved, to: f.url)
        try await scan(f.store, f.library)
        XCTAssertEqual(f.pin, f.command.destination)
        XCTAssertFalse(f.pinsCurrentFile())
    }

    func testCatalogRejectsForeignReplacementBeforeOrAfterAgentSave() async throws {
        for before in [true, false] {
            let f = try await fixture()
            defer { f.store.shutdownMonitoring() }
            if before { try Data(contentsOf: f.url).write(to: f.url, options: .atomic) }
            try agentSave(f)
            if !before { try Data(contentsOf: f.url).write(to: f.url, options: .atomic) }
            try await scan(f.store, f.library)
            XCTAssertEqual(f.pin, f.command.destination)
            XCTAssertFalse(f.pinsCurrentFile())
        }
    }

    func testForeignReplacementIsNeverAdopted() async throws {
        let f = try await fixture()
        defer { f.store.shutdownMonitoring() }
        let window = mount(f.store)
        defer { window.contentView = nil }
        let view = try await open(f, in: window)
        XCTAssertTrue(view.insertPlainLFText("Ours ", replacing: NSRange(location: 0, length: 0)))
        await save(f)
        let pin = try XCTUnwrap(f.pin)
        XCTAssertTrue(f.pinsCurrentFile())
        // Identical bytes keep the revision, so the editor can still save.
        try Data(contentsOf: f.url).write(to: f.url, options: .atomic)
        XCTAssertFalse(f.pinsCurrentFile())
        XCTAssertTrue(view.insertPlainLFText("More ", replacing: NSRange(location: 0, length: 0)))
        await save(f)
        XCTAssertEqual(try String(contentsOf: f.url, encoding: .utf8), "More Ours First\n")
        XCTAssertEqual(f.pin, pin)
        try await scan(f.store, f.library)
        XCTAssertFalse(f.store.matchesSavedDestination(pin))
    }

    func testFollowRequiresTheExactFileRootAndPath() async throws {
        let f = try await fixture()
        defer { f.store.shutdownMonitoring() }
        guard case .chosen(_, let root, let number) = f.pin else { return XCTFail("Missing pin") }
        let bytes = try Data(contentsOf: f.commandsURL)
        let old = FilesystemIdentity(systemNumber: root.systemNumber, fileNumber: number)
        let new = FilesystemIdentity(systemNumber: root.systemNumber, fileNumber: number + 1)
        func finish(_ id: DocumentID, path: String? = nil, replaced: FilesystemIdentity?, written: FilesystemIdentity?) {
            var write = DocumentWriteResult(
                libraryID: id.libraryID, path: path ?? id.relativePath, format: .markdown, operation: .replaceDocument,
                preview: false, applied: true, previousRevision: sha256("a"), revision: sha256("b"), byteCount: 1,
                diff: DocumentWriteDiff(unifiedDiff: "", truncated: false, addedLines: 1, removedLines: 1,
                                        totalHunks: 1, hasChanges: true, priorBytes: 1, newBytes: 1),
                filesystemIdentity: written
            )
            write.replacedIdentity = replaced
            f.store.followSavedDestinations(MarkdownEditorSaveCompletion(
                documentID: id, writeResult: write, savedData: Data(), savedText: "", hasRemainingUnsavedChanges: false
            ))
        }
        let elsewhere = FilesystemIdentity(systemNumber: root.systemNumber + 1, fileNumber: number)
        finish(f.id, replaced: nil, written: new)
        finish(f.id, replaced: old, written: nil)
        finish(f.id, replaced: elsewhere, written: new)
        finish(f.id, replaced: new, written: old)
        finish(f.id, replaced: old, written: .init(systemNumber: root.systemNumber + 1, fileNumber: number + 1))
        finish(f.id, path: "Trips/Moved.md", replaced: old, written: new)
        finish(.init(libraryID: f.id.libraryID, relativePath: "Trips/Moved.md"), replaced: old, written: new)
        finish(.init(libraryID: UUID(), relativePath: f.id.relativePath), replaced: old, written: new)
        XCTAssertEqual(f.pin, f.command.destination)
        XCTAssertEqual(try Data(contentsOf: f.commandsURL), bytes)
        // A pin to an earlier root stays put even with a matching file number.
        var stale = f.command
        let otherRoot = LibraryRootIdentity(systemNumber: root.systemNumber, fileNumber: root.fileNumber + 1, volumeUUID: root.volumeUUID)
        stale.destination = .chosen(f.id, root: otherRoot, fileNumber: number)
        try f.store.savedCommands.save(stale)
        finish(f.id, replaced: old, written: new)
        XCTAssertEqual(f.pin, stale.destination)
        try f.store.savedCommands.save(f.command)
        finish(f.id, replaced: old, written: new)
        XCTAssertEqual(f.pin, .chosen(f.id, root: root, fileNumber: number + 1))
    }

    func testUnrelatedSaveLeavesCommandsAloneAndFailedUpdateKeepsTheNote() async throws {
        let f = try await fixture()
        defer { f.store.shutdownMonitoring() }
        let window = mount(f.store)
        defer { window.contentView = nil }
        let bystander = try f.store.savedCommands.save(SavedCommand(name: "Copy", destination: .clipboard))
        let second = try f.store.savedCommands.save(SavedCommand(name: "Clip again", destination: f.command.destination))
        let view = try await open(f, in: window)
        XCTAssertTrue(view.insertPlainLFText("Both ", replacing: NSRange(location: 0, length: 0)))
        await save(f)
        XCTAssertTrue(f.pinsCurrentFile())
        XCTAssertEqual(f.store.savedCommands.commands.first { $0.id == second.id }?.destination, f.pin)
        XCTAssertEqual(f.store.savedCommands.commands.first { $0.id == bystander.id }, bystander)

        // Another copy of the app changed the commands. Keep its file and the note.
        let pin = f.pin
        let foreign = Data(#"{"version":1,"commands":[]}"#.utf8)
        try foreign.write(to: f.commandsURL, options: .atomic)
        XCTAssertTrue(view.insertPlainLFText("Kept ", replacing: NSRange(location: 0, length: 0)))
        await save(f)
        XCTAssertEqual(try String(contentsOf: f.url, encoding: .utf8), "Kept Both First\n")
        XCTAssertEqual(try Data(contentsOf: f.commandsURL), foreign)
        XCTAssertEqual(f.pin, pin)
        XCTAssertFalse(f.pinsCurrentFile())

        // No matching pin means no commands write, even with a stale copy in memory.
        f.store.savedCommands.reload()
        XCTAssertTrue(view.insertPlainLFText("Plain ", replacing: NSRange(location: 0, length: 0)))
        await save(f)
        XCTAssertEqual(try Data(contentsOf: f.commandsURL), foreign)
    }
}
