import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import SwiftUI
import XCTest

@MainActor
final class MarkdownWindowTests: XCTestCase, BoolWaitUntilTestSupport {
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
        var shown: [MarkdownWindow] = []
        coordinator.files.present = { shown.append($0) }
        XCTAssertTrue(coordinator.files.canQuit())
        coordinator.files.quitting = true
        let flushed = await store.flushWorkspaceDrafts()
        XCTAssertFalse(flushed)
        // A window can't open until termination is canceled.
        XCTAssertTrue(shown.isEmpty)
        coordinator.files.quitting = false
        XCTAssertEqual(shown.count, 1)
        XCTAssertTrue(shown.first === file)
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
        XCTAssertNil(file.notice)
        XCTAssertEqual(file.destination, .headingID(try XCTUnwrap(file.document.outline.last).id))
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
        host.layoutSubtreeIfNeeded()
        await file.edit()
        for _ in 0..<100 where !(window.firstResponder is MarkdownSourceTextView) {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        let view = try XCTUnwrap(firstSubview(of: MarkdownSourceTextView.self, in: host))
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
        for _ in 0..<100 where firstSubview(of: MarkdownSourceTextView.self, in: host) == nil {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        let recovery = try XCTUnwrap(firstSubview(of: MarkdownSourceTextView.self, in: host))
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

        let real = try fixture()
        let parent = real.deletingLastPathComponent()
        let linked = parent.deletingLastPathComponent().appendingPathComponent("Linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: parent)
        let direct = try MarkdownTarget.resolve(real, libraries: [])
        let aliased = try MarkdownTarget.resolve(linked.appendingPathComponent(real.lastPathComponent), libraries: [])
        let identity = try XCTUnwrap(LibraryRootIdentity.capture(at: parent))
        XCTAssertEqual(aliased.id, direct.id)
        XCTAssertEqual(aliased.url, direct.url)
        XCTAssertEqual(aliased.scope.rootIdentity, identity)
        XCTAssertEqual(direct.scope.rootIdentity, identity)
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

    func testExternalLaunchFailureIsDistinctFromBlockedFileLink() throws {
        let url = try fixture()
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let file = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        for link in ["plan.md", "file:///tmp/plan.md"] {
            file.handleLinkTap(link) { _ in XCTFail("A file link must stay blocked"); return true }
            XCTAssertTrue(file.notice?.contains("library") == true)
        }
        for link in ["mailto:test@example.com", "https://example.com", "http://example.com"] {
            var attempted: URL?
            file.handleLinkTap(link) { attempted = $0; return false }
            XCTAssertEqual(attempted?.absoluteString, link)
            XCTAssertTrue(file.notice?.contains("app") == true)
            XCTAssertFalse(file.notice?.contains("library") == true)
            file.handleLinkTap(link) { _ in true }
            XCTAssertNil(file.notice)
        }
    }

    func testFindEchoPreservesLaterMatchAndHeadingWhenEnteringEdit() async throws {
        let url = try fixture()
        try Data("# Plan\n\nCheck one\n\n## Route\n\nCheck two".utf8).write(to: url)
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        owner.present = { _ in }
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let file = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        let host = NSHostingView(rootView: MarkdownFileView(file: file))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let ready = await waitUntil { file.readerFind.searchableText() != nil }
        XCTAssertTrue(ready)
        file.find()
        file.readerFind.updateQuery("Check")
        file.find(.nextMatch)
        XCTAssertEqual(file.readerFind.currentIndex, 1)
        file.handleLinkTap("#Route")
        host.layoutSubtreeIfNeeded()
        try await file.reopen(nil)
        XCTAssertTrue(file.readerFind.isPresented)
        XCTAssertEqual(file.readerFind.currentIndex, 1)
        XCTAssertEqual(file.destination, .headingID("1-route"))
        await file.edit()
        XCTAssertTrue(file.session.isOpen)
        XCTAssertFalse(file.readerFind.isPresented)
        XCTAssertTrue(file.readerFind.matches.isEmpty)
        XCTAssertEqual(file.destination, .headingID("1-route"))
        await file.read()
        XCTAssertEqual(file.destination, .headingID("1-route"))
    }

    func testStandaloneLinksAndFindAcrossReopens() async throws {
        let url = try fixture()
        try Data("# Café\n\n## Route\n".utf8).write(to: url)
        let state = url.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Profile/state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        owner.present = { _ in }
        let target = try MarkdownTarget.resolve(url, libraries: [])
        let file = try MarkdownWindow(target: target, document: target.load(), store: store, owner: owner)
        let host = NSHostingView(rootView: MarkdownFileView(file: file))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let ready = await waitUntil { file.readerFind.searchableText() != nil }
        XCTAssertTrue(ready)
        file.find()
        file.readerFind.updateQuery("Route")
        XCTAssertEqual(file.readerFind.matches.count, 1)
        try await file.reopen(nil)
        file.readerFind.updateQuery("Café")
        XCTAssertEqual(file.readerFind.matches.count, 1)
        file.readerFind.close()
        file.handleLinkTap("plan.md")
        XCTAssertTrue(file.notice?.contains("library") == true)
        file.handleLinkTap("#caf%C3%A9")
        XCTAssertNil(file.notice)
        XCTAssertEqual(file.destination, .headingID("0-café"))
        file.handleLinkTap("#Missing")
        XCTAssertEqual(file.notice, AppStore.missingHeadingMessage("Missing", hasOutline: true))
        file.handleLinkTap("#")
        XCTAssertEqual(file.destination, .characterOffset(0))
        file.handleLinkTap("#Route")
        XCTAssertEqual(file.destination, .headingID("1-route"))
        // Flush the closing Find field before changing the file. It must not reclaim the jump.
        host.layoutSubtreeIfNeeded()
        try await file.reopen(nil)
        XCTAssertTrue(file.readerFind.matches.isEmpty)
        XCTAssertEqual(file.destination, .headingID("1-route"))
        try Data("# ROUTE\n\n# Café\n\n## Route\n".utf8).write(to: url)
        try await file.reopen(nil)
        XCTAssertEqual(file.destination, .headingID("2-route-1"))
        try Data("# Café\n\n## Route\n\n## Route\n".utf8).write(to: url)
        try await file.reopen(nil)
        XCTAssertNil(file.destination)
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
        let draft = editor.text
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
        let recovery = await restored.session.recoverDraft()
        XCTAssertEqual(recovery, .recovered(hasConflict: true))
        XCTAssertEqual(restored.session.text, draft)
        XCTAssertEqual(restored.session.conflict?.diskText, "External")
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

        window.notice = nil
        await window.read()
        XCTAssertTrue(window.session.isOpen)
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
        window.notice = nil
        await window.read()
        XCTAssertTrue(window.session.isOpen)
        XCTAssertEqual(window.notice, "Compare your changes with the saved file before returning to the reader.")
        XCTAssertFalse(owner.canQuit())
        XCTAssertEqual(window.notice, "Close this window and choose Keep a Copy before quitting.")

        _ = await window.session.close()
        owner.windows.removeAll()
    }
}
