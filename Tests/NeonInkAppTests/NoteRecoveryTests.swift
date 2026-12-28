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

    func testRejectedRegistryPreservesNestedLegacyFieldsOnImmediateSave() throws {
        let library = LibraryRecord(displayName: "Journal", rootPath: profile.appendingPathComponent("Journal").path)
        let encoded = try seed([NoteBuffer(id: UUID(), location: NoteLocation(library), text: "Earlier")])
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        var location = try XCTUnwrap(records[0]["location"] as? [String: Any])
        var record = try XCTUnwrap(location["library"] as? [String: Any])
        record["readingPositions"] = ["Entry.md": 42]
        location["library"] = record
        records[0]["location"] = location
        let original = try JSONSerialization.data(withJSONObject: records, options: .prettyPrinted)
        try original.write(to: notes)
        let registry = try JSONEncoder().encode(AppStateSnapshot(schemaVersion: 2))
        try registry.write(to: state)

        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        XCTAssertNotNil(store.workspaceError)
        let draft = try XCTUnwrap(store.noteDrafts.items.first)
        XCTAssertEqual(draft.buffer.text, "Earlier")
        draft.buffer.text = "Edited"
        store.saveImmediately()
        draft.buffer.text = "Latest"
        store.saveImmediately()
        XCTAssertEqual(try backups(), [original])
        XCTAssertEqual(try Data(contentsOf: state), registry)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Latest"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.rootPath))
    }

    func testMissingRegistryDoesNotArchiveOrdinaryDiscard() throws {
        try seed([NoteBuffer(id: UUID(), text: "Earlier")])
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.noteDrafts.items.removeAll()
        store.saveImmediately()
        XCTAssertEqual(try backups(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: notes.path))
    }

    func testUnknownFieldsSurviveRegistryCreationAndRelaunch() throws {
        let known = try seed([NoteBuffer(id: UUID(), text: "Earlier")])
        var records = try XCTUnwrap(JSONSerialization.jsonObject(with: known) as? [[String: Any]])
        records[0]["unknown"] = ["field": 42]
        let original = try JSONSerialization.data(withJSONObject: records)
        try original.write(to: notes)
        let first = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        first.saveImmediately()
        first.shutdownMonitoring()
        XCTAssertTrue(FileManager.default.fileExists(atPath: state.path))
        XCTAssertEqual(try backups(), [])

        let next = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { next.shutdownMonitoring() }
        XCTAssertNil(next.workspaceError)
        next.noteDrafts.items.removeAll()
        next.saveImmediately()
        XCTAssertEqual(try backups(), [original])
        XCTAssertFalse(FileManager.default.fileExists(atPath: notes.path))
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

    func testRepeatedReplacementDoesNotDuplicateSplitNote() async throws {
        let local = NoteBuffer(id: UUID(), text: "Local")
        let external = NoteBuffer(id: local.id, text: "External")
        let original = try seed([local, external])
        let drafts = NoteDrafts(state: state)
        drafts.launchNotice = nil
        try original.write(to: notes, options: .atomic)
        drafts.schedule()
        XCTAssertFalse(drafts.flush())
        drafts.launchNotice = nil
        let saved = await drafts.flushBeforeClosing()
        XCTAssertTrue(saved)
        XCTAssertNil(drafts.launchNotice)
        XCTAssertEqual(drafts.items.map(\.buffer.text), ["Local", "External"])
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

    func testResumeLabelsLeaveSameFilenameInDifferentFoldersAlone() throws {
        let library = LibraryRecord(displayName: "Journal", rootPath: profile.path)
        try seed(["North", "South"].map {
            NoteBuffer(id: UUID(), location: NoteLocation(library, $0), text: "Private", name: "Walk.md")
        })
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        XCTAssertEqual(NoteDraftRows(store: store).rows.map(\.menuLabel), [
            "Walk.md — Journal › North", "Walk.md — Journal › South"
        ])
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

    func testCanonicallyEquivalentBodiesKeepTheirSourceBytes() throws {
        let id = UUID()
        let bodies = ["Caf\u{e9}", "Cafe\u{301}"]
        try seed(bodies.map { NoteBuffer(id: id, text: $0) })
        let drafts = NoteDrafts(state: state)
        drafts.schedule()
        XCTAssertTrue(drafts.flush())
        let restored = NoteDrafts(state: state)
        XCTAssertEqual(restored.items.map { Data($0.buffer.text.utf8) }, bodies.map { Data($0.utf8) })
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

    func testSameBytesInNewFileStillBlockStaleCleanup() async throws {
        let original = try seed([NoteBuffer(id: UUID(), text: "Earlier")])
        let drafts = NoteDrafts(state: state)
        try original.write(to: notes, options: .atomic)
        drafts.items.removeAll()
        XCTAssertTrue(drafts.flush())
        await drafts.retryRecovery()
        XCTAssertTrue(drafts.items.isEmpty)
        XCTAssertEqual(try backups(), [])
        XCTAssertEqual(try Data(contentsOf: notes), original)
    }

    func testDiscardAfterStaleEditCancelsPendingMerge() async throws {
        try seed([NoteBuffer(id: UUID(), text: "Original")])
        let drafts = NoteDrafts(state: state)
        let replacement = try JSONEncoder().encode([NoteBuffer(id: UUID(), text: "Other")])
        try replacement.write(to: notes, options: .atomic)
        let draft = try XCTUnwrap(drafts.items.first)
        draft.buffer.text = "Local"
        XCTAssertFalse(drafts.flush())
        drafts.items.removeAll()
        await drafts.retryRecovery()
        XCTAssertTrue(drafts.flush())
        XCTAssertTrue(drafts.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: notes), replacement)
        XCTAssertEqual(try backups(), [])
    }

    func testSuccessfulCleanupClearsPreviousConflict() throws {
        let drafts = NoteDrafts(state: state)
        try seed([NoteBuffer(id: UUID(), text: "External")])
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Local"))]
        XCTAssertFalse(drafts.flush())
        try FileManager.default.removeItem(at: notes)
        drafts.items.removeAll()
        XCTAssertTrue(drafts.flush())
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Fresh"))]
        XCTAssertTrue(drafts.flush())
        XCTAssertNil(drafts.recoveryError)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Fresh"])
    }

    func testNewNoteSupersedesAsyncCleanupAfterConflict() throws {
        let drafts = NoteDrafts(state: state)
        try seed([NoteBuffer(id: UUID(), text: "External")])
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Local"))]
        XCTAssertFalse(drafts.flush())
        try FileManager.default.removeItem(at: notes)
        drafts.items.removeAll()
        drafts.persist()
        // Stay on the main actor until the next flush so cleanup cannot call finish first.
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Fresh"))]
        XCTAssertTrue(drafts.flush())
        XCTAssertNil(drafts.recoveryError)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Fresh"])
    }

    func testSupersededCleanupStillProtectsExternalFile() async throws {
        let drafts = NoteDrafts(state: state)
        let external = try seed([NoteBuffer(id: UUID(), text: "External")])
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Local"))]
        XCTAssertFalse(drafts.flush())
        drafts.items.removeAll()
        drafts.persist()
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Fresh"))]
        XCTAssertFalse(drafts.flush())
        XCTAssertEqual(try Data(contentsOf: notes), external)
        let saved = await drafts.flushBeforeClosing()
        XCTAssertTrue(saved)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Fresh", "External"])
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

    func testStaleRemovalLeavesExternalFileInPlace() throws {
        try seed([NoteBuffer(id: UUID(), text: "Earlier")])
        let drafts = NoteDrafts(state: state)
        let replacement = try JSONEncoder().encode([NoteBuffer(id: UUID(), text: "External")])
        try replacement.write(to: notes)
        drafts.items.removeAll()
        XCTAssertTrue(drafts.flush())
        XCTAssertNotNil(drafts.launchNotice)
        XCTAssertEqual(try Data(contentsOf: notes), replacement)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["External"])
    }
}
