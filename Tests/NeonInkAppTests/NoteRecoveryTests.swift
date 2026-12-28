import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class NoteRecoveryTests: XCTestCase {
    private let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var state: URL { profile.appendingPathComponent("state.json") }
    private var notes: URL { state.appendingPathExtension("notes") }

    @discardableResult
    private func seed(_ buffers: [NoteBuffer]) throws -> Data {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        addTeardownBlock { [profile] in try? FileManager.default.removeItem(at: profile) }
        let data = try JSONEncoder().encode(buffers)
        try data.write(to: notes)
        return data
    }

    private func backups() throws -> [Data] {
        try FileManager.default.contentsOfDirectory(at: profile, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(notes.lastPathComponent + ".") }
            .map { try Data(contentsOf: $0) }
    }

    func testRetrySkipsDiscardedAndTransientChangesButKeepsExternalEdits() async throws {
        let removed = NoteBuffer(id: UUID(), text: "Discarded")
        let kept = NoteBuffer(id: UUID(), text: "Keep")
        try seed([removed, kept])
        let drafts = NoteDrafts(state: state)
        drafts.items.removeFirst()
        let active = try XCTUnwrap(drafts.items.first)
        active.buffer.selection = EditorSelection(location: 2)
        active.buffer.requiresChoice = false
        let changed = NoteBuffer(id: removed.id, text: "External")
        try JSONEncoder().encode([removed, kept, changed]).write(to: notes, options: .atomic)
        XCTAssertFalse(drafts.flush())
        drafts.launchNotice = nil
        let saved = await drafts.flushBeforeClosing()
        XCTAssertTrue(saved)
        XCTAssertNil(drafts.launchNotice)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Keep", "External"])
        XCTAssertEqual(try backups(), [])
    }

    func testResumeLabelsDistinguishCopiesAndKeepTheirDraftsWhenOpened() throws {
        let id = UUID()
        let name = "Lighthouse walk.md"
        try seed([
            NoteBuffer(id: id, text: "First body", name: name),
            NoteBuffer(id: UUID(), text: "Other body", name: "Journal.md"),
            NoteBuffer(id: id, text: "Second body", name: name)
        ])
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let view = NoteDraftRows(store: store)
        let rows = view.rows
        let labels = [
            "Lighthouse walk.md (Copy 1) — Choose Folder",
            "Journal.md — Choose Folder",
            "Lighthouse walk.md (Copy 2) — Choose Folder"
        ]
        XCTAssertEqual(rows.map(\.menuLabel), labels)
        XCTAssertEqual(rows.map(\.id), store.noteDrafts.items.map(\.id))
        let second = try XCTUnwrap(rows.last)
        store.showNote(second.draft)
        XCTAssertEqual(store.noteDrafts.active?.buffer.text, "Second body")
        XCTAssertEqual(view.rows.map(\.menuLabel), labels)
        let first = try XCTUnwrap(rows.first)
        store.showNote(first.draft)
        XCTAssertEqual(store.noteDrafts.active?.buffer.text, "First body")
        XCTAssertEqual(view.rows.map(\.menuLabel), labels)
        XCTAssertEqual(view.rows.map(\.id), rows.map(\.id))
        XCTAssertEqual(store.noteDrafts.items.map(\.filename), [name, "Journal.md", name])
    }

    func testConflictingIDsSurviveQueuedAndImmediateWrites() throws {
        let first = NoteBuffer(id: UUID(), text: "First")
        let second = NoteBuffer(id: first.id, text: "Second")
        let original = try seed([first, first, second, second])
        let drafts = NoteDrafts(state: state)
        XCTAssertNotNil(drafts.launchNotice)
        XCTAssertEqual(drafts.items.map(\.buffer.text), ["First", "Second"])
        let ids = drafts.items.map(\.id)
        XCTAssertEqual(Set(ids).count, 2)
        let draft = try XCTUnwrap(drafts.items.first)
        draft.buffer.text = "Intermediate"
        drafts.persist()
        draft.buffer.text = "Latest"
        XCTAssertTrue(drafts.flush())
        XCTAssertEqual(try backups(), [original])
        let files = try FileManager.default.contentsOfDirectory(at: profile, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 2)
        for url in files {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }
        let restored = NoteDrafts(state: state)
        XCTAssertEqual(restored.items.map(\.id), ids)
        XCTAssertEqual(restored.items.map(\.buffer.text), ["Latest", "Second"])
        XCTAssertNil(restored.launchNotice)
    }

    func testStaleEditAndRetryPreserveReplacementWithSameID() async throws {
        let id = UUID()
        try seed([NoteBuffer(id: id, text: "Earlier")])
        let drafts = NoteDrafts(state: state)
        let replacement = try JSONEncoder().encode([NoteBuffer(id: id, text: "External")])
        try replacement.write(to: notes, options: .atomic)
        let draft = try XCTUnwrap(drafts.items.first)
        draft.buffer.text = "Local"
        XCTAssertFalse(drafts.flush())
        XCTAssertEqual(try Data(contentsOf: notes), replacement)
        XCTAssertTrue(drafts.needsFlush)
        let saved = await drafts.flushBeforeClosing()
        XCTAssertTrue(saved)
        XCTAssertEqual(try backups(), [replacement])
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Local", "External"])
    }

    func testDiscardSkipsEarlierAutosavesButKeepsNewerExternalVersion() async throws {
        let id = UUID()
        let kept = NoteBuffer(id: UUID(), text: "Keep")
        try seed([NoteBuffer(id: id, text: "Original"), kept])
        let drafts = NoteDrafts(state: state)
        let draft = try XCTUnwrap(drafts.items.first)
        draft.buffer.text = "First autosave"
        XCTAssertTrue(drafts.flush())
        let earlier = draft.buffer
        draft.buffer.text = "Second autosave"
        XCTAssertTrue(drafts.flush())
        let newer = NoteBuffer(id: id, text: "Another session")
        try JSONEncoder().encode([newer, earlier, draft.buffer, kept]).write(to: notes, options: .atomic)
        draft.buffer.text = "Discard me"
        drafts.items.removeFirst()
        XCTAssertFalse(drafts.flush())
        let saved = await drafts.flushBeforeClosing()
        XCTAssertTrue(saved)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Keep", "Another session"])
        XCTAssertEqual(try backups(), [])
    }

    func testPublishedNoteDoesNotReturnFromAnEarlierAutosave() async throws {
        let kept = NoteBuffer(id: UUID(), text: "Keep")
        try seed([kept])
        let root = profile.appendingPathComponent("Journal")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        let draft = store.resumeTestDraft(at: .library(library.id))
        draft.buffer.text = "Autosaved"
        await draft.probe?.value
        XCTAssertTrue(store.noteDrafts.flush())
        let external = NoteBuffer(id: UUID(), text: "External")
        try JSONEncoder().encode([draft.buffer, kept, external]).write(to: notes, options: .atomic)
        draft.buffer.text = "Published"
        await store.saveNote(draft)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Published.md")), Data("Published".utf8))
        XCTAssertFalse(store.noteDrafts.flush())
        let saved = await store.noteDrafts.flushBeforeClosing()
        XCTAssertTrue(saved)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Keep", "External"])
        XCTAssertEqual(try backups(), [])
    }

    func testExternalFileAppearingAfterLaunchSurvivesFirstWrite() throws {
        let drafts = NoteDrafts(state: state)
        let replacement = try seed([NoteBuffer(id: UUID(), text: "External")])
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Local"))]
        XCTAssertFalse(drafts.flush())
        XCTAssertEqual(try Data(contentsOf: notes), replacement)
    }
}
