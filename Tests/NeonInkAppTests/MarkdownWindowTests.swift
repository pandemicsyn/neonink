import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import SwiftUI
import XCTest

@MainActor
final class MarkdownWindowTests: XCTestCase {
    func testColdAndWarmBatchesRemainOrdered() async throws {
        let delegate = NeonInkAppDelegate()
        let files = ["First.md", "Two #3.md", "Third.md"].map { URL(fileURLWithPath: "/tmp/" + $0) }
        delegate.application(NSApplication.shared, open: [files[0], try XCTUnwrap(URL(string: "https://example.com")), files[1]])
        var received: [URL] = []
        delegate.incomingFiles.install { url in
            await Task.yield()
            received.append(url)
        }
        delegate.application(NSApplication.shared, open: [files[2]])
        for _ in 0..<100 where received.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(received, files)
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Loose")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let url = folder.appendingPathComponent("Guide #1%.md")
        try Data("# Winter\r\n\r\n## Route\r\n".utf8).write(to: url)
        return url
    }

    func testConnectedIdentityOverlapExclusionAndAlias() throws {
        let url = try fixture()
        let parent = url.deletingLastPathComponent()
        var library = LibraryRecord(displayName: "Notes", rootPath: parent.path)
        let outer = LibraryRecord(displayName: "All", rootPath: parent.deletingLastPathComponent().path)
        let target = try MarkdownTarget.resolve(url, libraries: [library])
        XCTAssertTrue(target.connected)
        XCTAssertEqual(target.id, DocumentID(libraryID: library.id, relativePath: url.lastPathComponent))
        XCTAssertThrowsError(try MarkdownTarget.resolve(url, libraries: [library, outer]))
        library.exclusions = ["*.md"]
        XCTAssertFalse(try MarkdownTarget.resolve(url, libraries: [library]).connected)
        let alias = parent.appendingPathComponent("Alias.md")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        XCTAssertEqual(try MarkdownTarget.resolve(alias, libraries: []).id, try MarkdownTarget.resolve(url, libraries: []).id)
        XCTAssertThrowsError(try MarkdownTarget.resolve(parent, libraries: []))
        XCTAssertThrowsError(try MarkdownTarget.resolve(url.appendingPathExtension("md"), libraries: []))
        XCTAssertThrowsError(try MarkdownTarget.resolve(XCTUnwrap(URL(string: "file://server/path.md")), libraries: []))
    }

    func testConnectedOpenSelectsExactDocumentWithoutLooseWindow() async throws {
        let url = try fixture()
        let folder = url.deletingLastPathComponent()
        let state = folder.deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        // Seed an already connected library without racing a first scan against fixture teardown.
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path, rootIdentity: LibraryRootIdentity.capture(at: folder))
        store.libraries = [library]
        store.saveImmediately()
        let coordinator = AppSceneCoordinator()
        coordinator.files.store = store
        coordinator.files.present = { _ in XCTFail("Unexpected loose window") }
        var raised = false
        coordinator.registerMainWindow { raised = true }
        try await coordinator.openMarkdownFile(url)
        XCTAssertTrue(raised)
        XCTAssertEqual(store.loadedDocument?.id, DocumentID(libraryID: library.id, relativePath: url.lastPathComponent))
        XCTAssertEqual(store.libraries.count, 1)
        XCTAssertTrue(coordinator.files.windows.isEmpty)
    }

    func testLooseMarkdownFlushesWhenSwitchingToReadAndWhenQuitting() async throws {
        let url = try fixture()
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving()
        let coordinator = AppSceneCoordinator()
        coordinator.files.store = store
        coordinator.files.present = { _ in }
        try await coordinator.openMarkdownFile(url)
        let file = try XCTUnwrap(coordinator.files.windows.values.first)
        await file.edit()
        file.session.updateText("Read this\n")
        await file.read()
        XCTAssertFalse(file.session.isOpen)
        XCTAssertEqual(try Data(contentsOf: url), Data("Read this\r\n".utf8))
        await file.edit()
        file.session.updateText(file.session.text + "And this\n")
        XCTAssertTrue(coordinator.files.canQuit())
        XCTAssertTrue(store.needsWorkspaceDraftFlush)
        let flushed = await store.flushWorkspaceDrafts()
        XCTAssertTrue(flushed)
        XCTAssertEqual(try Data(contentsOf: url), Data("Read this\r\nAnd this\r\n".utf8))
    }

    func testQuitConflictBringsTheCorrectFinderWindowForward() async throws {
        let url = try fixture()
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving()
        let coordinator = AppSceneCoordinator()
        coordinator.files.store = store
        coordinator.files.present = { _ in }
        try await coordinator.openMarkdownFile(url)
        let file = try XCTUnwrap(coordinator.files.windows.values.first)
        await file.edit()
        file.session.updateText("My changes")
        try Data("External edit".utf8).write(to: url, options: .atomic)
        var shown: MarkdownWindow?
        coordinator.files.present = { shown = $0 }
        XCTAssertTrue(coordinator.files.canQuit())
        coordinator.files.quitting = true
        let flushed = await store.flushWorkspaceDrafts()
        XCTAssertFalse(flushed)
        coordinator.files.quitting = false
        XCTAssertTrue(shown === file)
        XCTAssertEqual(file.notice, MarkdownWindows.quitNotice(canSave: false))
        XCTAssertEqual(file.session.text, "My changes")
        XCTAssertEqual(try Data(contentsOf: url), Data("External edit".utf8))
    }

    func testRepeatedOpenPreservesCurrentEditorAndQuitProtectsWork() async throws {
        let url = try fixture()
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let coordinator = AppSceneCoordinator()
        coordinator.files.store = store
        coordinator.files.present = { _ in }
        try await coordinator.openMarkdownFile(url, heading: "Route")
        let file = try XCTUnwrap(coordinator.files.windows.values.first)
        file.follow(.init(title: "route"))
        XCTAssertNotNil(file.notice)
        file.notice = nil
        let revisionBeforeJump = file.revision
        file.jump("route")
        XCTAssertEqual(file.destination, .headingID(try XCTUnwrap(file.document.outline.last).id))
        XCTAssertEqual(file.revision, revisionBeforeJump + 1)
        await file.edit()
        file.session.updateText(file.session.text + "Unsaved")
        let alias = url.deletingLastPathComponent().appendingPathComponent("Alias.md")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        try await coordinator.openMarkdownFile(alias)
        XCTAssertEqual(coordinator.files.windows.count, 1)
        XCTAssertTrue(coordinator.files.windows.values.first === file)
        XCTAssertTrue(file.session.text.hasSuffix("Unsaved"))
        XCTAssertFalse(coordinator.files.canQuit())
        _ = await file.session.close()
        XCTAssertTrue(coordinator.files.canQuit())
        coordinator.files.windows.removeAll()
        store.libraries = [LibraryRecord(displayName: "Added", rootPath: url.deletingLastPathComponent().path)]
        try await coordinator.openMarkdownFile(url)
        let recovered = try XCTUnwrap(coordinator.files.windows.values.first)
        await recovered.edit()
        XCTAssertTrue(recovered.session.hasRecoverableDraft)
    }

    func testStandaloneEditorFocusScrollAndDeferredQuit() async throws {
        let url = try fixture()
        try String(repeating: "A long field note.\n\n", count: 500).write(to: url, atomically: true, encoding: .utf8)
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let file = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        let host = NSHostingView(rootView: MarkdownFileView(file: file))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        func editor(in view: NSView) -> MarkdownSourceTextView? {
            if let text = view as? MarkdownSourceTextView { return text }
            for child in view.subviews {
                if let text = editor(in: child) { return text }
            }
            return nil
        }
        host.layoutSubtreeIfNeeded()
        await file.edit()
        for _ in 0..<100 where !(window.firstResponder is MarkdownSourceTextView) {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        let view = try XCTUnwrap(editor(in: host))
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(view.selectedRange().location, 0)
        XCTAssertLessThan(view.visibleRect.minY, 5)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(view.isEditable)
        owner.quitting = true
        for _ in 0..<100 where view.isEditable { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(view.isEditable)
        owner.quitting = false
        for _ in 0..<100 where !view.isEditable { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(view.isEditable)
        XCTAssertFalse(window.firstResponder === view, "Refreshing the editor must not steal focus")
        view.onReturnToReaderShortcut?()
        for _ in 0..<100 where file.session.isOpen { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(file.session.isOpen)

        let draft = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        await draft.edit()
        draft.session.updateText(draft.session.text + "A private draft")
        let closed = await draft.session.close()
        XCTAssertTrue(closed)
        await file.edit()
        XCTAssertTrue(file.session.hasRecoverableDraft)
        for _ in 0..<100 where editor(in: host) == nil {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        let recovery = try XCTUnwrap(editor(in: host))
        XCTAssertFalse(recovery.isEditable)
        for _ in 0..<100 where recovery.visibleRect.minY > 5 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertLessThan(recovery.visibleRect.minY, 5)
        _ = await file.session.discardDraft()
        for _ in 0..<100 where window.firstResponder !== recovery { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(window.firstResponder === recovery)
    }

    func testVerifiedTemporaryDirectoryAlias() throws {
        let url = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let scope = try MarkdownTarget.standalone(url.appendingPathComponent("Example.md")).scope
        XCTAssertNotNil(scope.rootIdentity)
    }

    func testSwappedLeafCannotRedirectReader() throws {
        let url = try fixture()
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let other = url.deletingLastPathComponent().appendingPathComponent("Other.md")
        try FileManager.default.moveItem(at: url, to: other)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: other)
        XCTAssertThrowsError(try target.load())
    }

    func testHeadingJumpSurvivesInsertingAnEarlierHeading() async throws {
        let url = try fixture()
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let window = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        window.jump("route")
        XCTAssertEqual(window.destination, .headingID("1-route"))
        await window.edit()
        window.session.updateText("# Preface\n\n" + window.session.text)
        guard case .saved = await window.session.save() else { return XCTFail("Save failed") }
        await window.read()
        XCTAssertFalse(window.session.isOpen)
        XCTAssertEqual(window.destination, .headingID("2-route"))
    }

    func testLooseReadSaveConflictAndRecovery() async throws {
        let url = try fixture()
        let sibling = url.deletingLastPathComponent().appendingPathComponent("Private.md")
        try Data("Secret".utf8).write(to: sibling)
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let window = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        window.follow(.init(title: "Route"))
        XCTAssertEqual(window.destination, .headingID(try XCTUnwrap(window.document.outline.last).id))
        window.follow(.init(title: "Unknown"))
        XCTAssertNotNil(window.notice)
        window.notice = nil
        await window.edit()
        let editor = window.session
        XCTAssertTrue(editor.isEditable, window.notice ?? "")
        editor.updateText(editor.text + "Snow\n")
        XCTAssertTrue(window.needsAttention)
        guard case .saved = await editor.save() else { return XCTFail(editor.statusMessage ?? "Save failed") }
        XCTAssertEqual(try Data(contentsOf: url), Data("# Winter\r\n\r\n## Route\r\nSnow\r\n".utf8))
        editor.updateText(editor.text + "Draft\n")
        try Data("External".utf8).write(to: url, options: .atomic)
        guard case .conflict = await editor.save() else { return XCTFail("Expected a conflict") }
        XCTAssertTrue(editor.hasActiveConflict)
        XCTAssertEqual(try Data(contentsOf: url), Data("External".utf8))
        let closed = await editor.close()
        XCTAssertTrue(closed)
        _ = try await store.editorDraftStore.pruneLibraries(keeping: [])
        let restored = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        await restored.edit()
        XCTAssertTrue(restored.session.hasRecoverableDraft)
        _ = await restored.session.recoverDraft()
        XCTAssertTrue(restored.session.text.contains("Draft"))
        XCTAssertTrue(store.libraries.isEmpty)
        XCTAssertTrue(store.latestSnapshotsByLibrary.isEmpty)
        let otherID = DocumentID(libraryID: target.scope.id, relativePath: sibling.lastPathComponent)
        let other = try DocumentLoader.load(documentID: otherID, in: target.scope)
        let restricted = MarkdownEditorSession(stateURL: state, draftStore: store.editorDraftStore, scope: target.scope, file: target.id)
        guard case .rejected = await restricted.open(document: other, in: target.scope) else { return XCTFail("Sibling accepted") }
        XCTAssertEqual(try Data(contentsOf: sibling), Data("Secret".utf8))
        _ = await restored.session.close()
    }

    func testStandaloneCloseQuitAndReaderNoticesMatchAvailableActions() async throws {
        XCTAssertEqual(
            MarkdownWindow.closePromptMessage,
            "Keep a Copy saves your edits in Neon Ink and leaves the file unchanged. Reopen the file and choose Review Changes to see them."
        )
        XCTAssertEqual(
            MarkdownWindows.quitNotice(canSave: true),
            "Save your changes, or close this window and choose Keep a Copy before quitting."
        )
        XCTAssertEqual(
            MarkdownWindows.quitNotice(canSave: false),
            "Close this window and choose Keep a Copy before quitting."
        )

        let url = try fixture()
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        owner.present = { _ in }
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let window = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        owner.windows[target.url] = window

        await window.edit()
        window.follow(.init(title: "Route"))
        XCTAssertEqual(window.notice, "Switch to the reader to jump to a heading.")

        window.session.updateText(window.session.text + "Unsaved\n")
        window.follow(.init(title: "Route"))
        XCTAssertEqual(window.notice, "Save your changes to return to the reader.")

        await window.read()
        XCTAssertEqual(window.notice, "Save your changes to return to the reader.")
        XCTAssertFalse(owner.canQuit())
        XCTAssertEqual(
            window.notice,
            "Save your changes, or close this window and choose Keep a Copy before quitting."
        )

        try Data("External\n".utf8).write(to: url, options: .atomic)
        guard case .conflict = await window.session.save() else { return XCTFail("Expected a conflict") }
        XCTAssertFalse(window.paneState.isStandardSaveEnabled)
        window.follow(.init(title: "Route"))
        XCTAssertEqual(window.notice, "Compare your changes with the saved file before returning to the reader.")
        await window.read()
        XCTAssertEqual(window.notice, "Compare your changes with the saved file before returning to the reader.")
        XCTAssertFalse(owner.canQuit())
        XCTAssertEqual(window.notice, "Close this window and choose Keep a Copy before quitting.")

        _ = await window.session.close()
        owner.windows.removeAll()
    }
}
