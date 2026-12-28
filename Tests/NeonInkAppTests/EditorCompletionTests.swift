import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI
import XCTest

@MainActor
final class EditorCompletionTests: XCTestCase {
    private let original = "# One\n## Other\n\n😀 [[#O"
    private lazy var view = MarkdownSourceTextView.makeTextKit2Editor()
    private var window: NSWindow!
    private var completion: EditorCompletionController { view.completion! }

    private func host() {
        let theme = AppearancePreferences.default.snapshot(for: .light)
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 280, height: 320),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        view.frame = scroll.bounds
        scroll.documentView = view
        view.fallbackUndoManager = UndoManager()
        view.applyThemeSnapshot(theme)
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: theme)
        XCTAssertTrue(window.makeFirstResponder(view))
        load(original)
    }

    private func suggestions(in panel: NSPanel?) -> [CompletionRowButton] {
        panel?.contentView?.subviews.compactMap { $0 as? CompletionRowButton } ?? []
    }

    private func hint(in panel: NSPanel?) -> String? {
        panel?.contentView?.subviews.lazy.compactMap { $0 as? NSTextField }.first?.stringValue
    }

    private func load(_ text: String) {
        view.replaceDocumentTextWithoutUndo(text, selection: .init(location: text.utf16.count), clearUndoStack: true)
        view.layoutSubtreeIfNeeded()
        completion.changed(text)
    }

    private func cleanup() {
        completion.close()
        window.close()
    }

    func testArrowsTabAndSingleUndoRedo() async throws {
        host()
        defer { cleanup() }
        await completion.request?.value
        let list = try XCTUnwrap(completion.panel?.contentView)
        XCTAssertEqual(list.accessibilityLabel(), "Markdown suggestions")
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertLessThanOrEqual(list.frame.width, 280)
        view.doCommand(by: #selector(NSResponder.moveUp(_:)))
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        let result = original + "ther]]"
        XCTAssertEqual(Array(view.string.utf8), Array(result.utf8))
        XCTAssertNil(completion.panel)
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(Array(view.string.utf8), Array(original.utf8))
        XCTAssertFalse(undo.canUndo)
        undo.redo()
        XCTAssertEqual(Array(view.string.utf8), Array(result.utf8))
        XCTAssertNil(completion.panel)
    }

    func testUpAndDownMoveInOppositeDirectionsAndWrap() async throws {
        host()
        defer { cleanup() }
        let start = "# One\n## Two\n## Three\n\n[[#"
        load(start)
        await completion.request?.value
        let rows = suggestions(in: completion.panel)
        XCTAssertEqual(rows.count, 3)
        let second = try XCTUnwrap(rows.dropFirst().first?.accessibilityLabel())
        view.doCommand(by: #selector(NSResponder.moveUp(_:)))
        XCTAssertEqual(rows.map { $0.isAccessibilitySelected() }, [false, false, true])
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(rows.map { $0.isAccessibilitySelected() }, [true, false, false])
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, start + second + "]]")
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(view.string, start)
        undo.redo()
        XCTAssertEqual(view.string, start + second + "]]")
    }

    func testUndoAndRedoInAnAttachedEditorNeverReopenSuggestions() async {
        let undoController = EditorUndoController()
        let coordinator = EditorTextViewBridge(
            text: .constant(original), selection: .constant(.init()), documentID: "test", themeSnapshot: lightTheme, undoController: undoController
        ).makeCoordinator()
        view = undoController.attach(
            coordinator: coordinator, to: NSScrollView(), accessibilityLabel: "Editor", isEditable: true, themeSnapshot: lightTheme
        )
        coordinator.textView = view
        host()
        defer {
            view.delegate = nil
            cleanup()
        }
        undoController.recordSynchronizedText(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, original + "ther]]")
        let undo = undoController.undoManager
        undo.undo()
        XCTAssertEqual(view.string, original)
        XCTAssertNil(completion.request)
        XCTAssertNil(completion.panel)
        undo.redo()
        XCTAssertEqual(view.string, original + "ther]]")
        XCTAssertNil(completion.request)
        XCTAssertNil(completion.panel)
        XCTAssertTrue(undoController.activeCoordinator === coordinator, "Undo must go through the attached editor")
    }

    func testEscapeStaysInDraftAndReturnRequiresMatch() async {
        host()
        defer { cleanup() }
        var cancelled = false
        view.onCancelDraft = { cancelled = true }
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.cancelOperation(nil)
        XCTAssertFalse(cancelled)
        completion.changed(original)
        await completion.request?.value
        XCTAssertNil(completion.panel)
        view.cancelOperation(nil)
        XCTAssertTrue(cancelled)
        view.insertText("n", replacementRange: view.selectedRange())
        completion.changed(view.string)
        XCTAssertNil(completion.request)
        load(original + "n")
        await completion.request?.value
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, original + "ne]]")
        load(original + "zzz")
        await completion.request?.value
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, original + "zzz\n")
    }

    func testMarkedTextAndStaleCodeResult() async {
        host()
        defer { cleanup() }
        let earlier = completion.request
        load("# One\n\n```\n[[#O")
        await earlier?.value
        await completion.request?.value
        XCTAssertNil(completion.panel)
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertFalse(completion.handle(#selector(NSResponder.insertTab(_:))))
        completion.changed(view.string)
        XCTAssertNil(completion.panel)
        XCTAssertNil(completion.request)
        view.unmarkText()
    }

    func testLateResultsNeverReplaceNewerSuggestions() async throws {
        host()
        defer { cleanup() }
        completion.close()
        let provider = EditorCompletionProvider(.buffer)
        let entered = XCTestExpectation(description: "The first lookup has its results")
        let (stream, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        // Waiting on another task holds the first results even after their request is cancelled.
        let hold = Task { for await _ in stream {} }
        view.completion = EditorCompletionController(
            view: view, source: .buffer, document: "test", theme: lightTheme,
            results: { token, text, source in
                let rows = await provider.results(token, text: text, snapshot: source)
                if text.hasPrefix("# Old") {
                    entered.fulfill()
                    await hold.value
                }
                return rows
            }
        )
        load("# Old\n\n[[#O")
        let first = try XCTUnwrap(completion.request)
        let reached = await XCTWaiter.fulfillment(of: [entered], timeout: 5)
        XCTAssertEqual(reached, .completed)
        load("# New\n\n[[#N")
        let second = try XCTUnwrap(completion.request)
        guard await finishes(second) else { return XCTFail("A newer lookup must not wait for the held one") }
        let panel = try XCTUnwrap(completion.panel)
        XCTAssertEqual(suggestions(in: panel).map { $0.accessibilityLabel() }, ["New"])
        release.finish()
        await first.value
        XCTAssertTrue(completion.panel === panel)
        XCTAssertEqual(suggestions(in: completion.panel).map { $0.accessibilityLabel() }, ["New"])
    }

    func testNativeTypingThroughCoordinator() async throws {
        host()
        defer { cleanup() }
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let bridge = EditorTextViewBridge(text: .constant(original), selection: .constant(.init()), documentID: "test", themeSnapshot: theme)
        let coordinator = bridge.makeCoordinator()
        coordinator.textView = view
        coordinator.undoController.observeTextStorage(of: view)
        coordinator.undoController.recordSynchronizedText(original)
        view.delegate = coordinator
        defer { view.delegate = nil }
        view.insertText("n", replacementRange: view.selectedRange())
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, original + "ne]]")
        XCTAssertNil(completion.panel)
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(view.string, original + "n")
        XCTAssertNil(completion.request)
        undo.redo()
        XCTAssertEqual(view.string, original + "ne]]")
        XCTAssertNil(completion.request)
    }

    func testMouseAndFocusLoss() async throws {
        host()
        defer { cleanup() }
        await completion.request?.value
        let row = try XCTUnwrap(completion.panel?.contentView?.subviews.first as? NSButton)
        XCTAssertEqual(row.accessibilityLabel(), "One")
        row.performClick(nil)
        XCTAssertEqual(view.string, original + "ne]]")
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        window.makeFirstResponder(nil)
        XCTAssertNil(completion.panel)
    }
}

extension EditorCompletionTests {
    func testLibraryScopeExclusionsCloudAndIndexedHeadings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Synthetic", rootPath: root.path, exclusions: ["Hidden"])
        let database = root.appendingPathComponent("index.sqlite")
        let index = try SearchIndex(databaseURL: database)
        let search = SearchIndexCoordinator(databaseURL: database, initialIndex: index)
        var items: [DocumentItem] = []
        for (path, tag) in [("Note.md", "travel/japan"), ("Hidden/Secret.md", "excluded"),
                            ("Cloud.md", "placeholder"), ("Elsewhere.md", "other")] {
            let id = DocumentID(libraryID: tag == "other" ? UUID() : library.id, relativePath: path)
            let item = DocumentItem(id: id, title: path, fileName: (path as NSString).lastPathComponent,
                                    relativePath: path, directoryPath: (path as NSString).deletingLastPathComponent,
                                    format: .markdown, fileSize: 20, modifiedAt: nil, isCloudOnly: tag == "placeholder")
            if id.libraryID == library.id { items.append(item) }
            let target = LibraryRecord(id: id.libraryID, displayName: "Fixture", rootPath: root.path)
            let text = "## Tokyo\n\n#\(tag)"
            if id.libraryID == library.id { try writeUTF8(text, to: path, in: root) }
            // Headings come from the note itself, even when the index is behind.
            let indexed = path == "Note.md" ? text.replacingOccurrences(of: "Tokyo", with: "Kyoto") : text
            try await index.upsert(.make(item: item, library: target, revision: "1", source: indexed))
        }
        host()
        defer { cleanup() }
        func configure(_ inventory: [DocumentItem], revision: UInt64) {
            let source = EditorCompletionSource(library: library, path: "Source.md", items: inventory, search: search,
                                                revision: revision, metadataRevision: Int(revision))
            EditorCompletionController.configure(view, source: source, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        }
        configure(items, revision: 1)
        for command in [#selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertNewline(_:))] {
            load("#travel")
            await completion.request?.value
            XCTAssertNotNil(completion.panel)
            XCTAssertFalse(completion.handle(command))
            XCTAssertNil(completion.panel)
        }
        let indented = "   #fe #ferry"
        let partial = try XCTUnwrap(MarkdownCompletion.token(in: indented as NSString, caret: 6))
        let indentedProvider = EditorCompletionProvider(EditorCompletionSource(
            library: library, path: "Source.md", items: items, search: search, revision: 1, metadataRevision: 1
        ))
        let nearby = await indentedProvider.results(partial, text: indented)
        XCTAssertEqual(nearby.map(\.target), ["ferry"])
        load("[[No")
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        configure([], revision: 2)
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await completion.request?.value
        XCTAssertNil(completion.panel)
        XCTAssertEqual(view.string, "[[No")
        let provider = EditorCompletionProvider(.init(library: library, path: "Source.md", items: items, search: search,
                                                      revision: 1, metadataRevision: 1))
        let buffer = "---\ntags: [local/yaml]\n---\n#local/body #tr #travel #"
        let localToken = try XCTUnwrap(MarkdownCompletion.token(in: buffer as NSString, caret: buffer.utf16.count))
        let localRows = await provider.results(localToken, text: buffer)
        XCTAssertEqual(localRows.map(\.target), ["local", "local/body", "local/yaml", "tr", "travel", "travel/japan"])
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await provider.results(try XCTUnwrap(MarkdownCompletion.token(in: "[[", caret: 2)), text: "[[")
        }
        let stale = try await cancelled.value
        XCTAssertTrue(stale.isEmpty)
        for (input, expected) in [("[[", ["Note"]), ("[[Note#", ["Tokyo"]), ("here #", ["travel", "travel/japan"]),
                                  ("[[Cloud#", []), ("[[Hidden/Secret#", []), ("[[Elsewhere#", [])] {
            let token = try XCTUnwrap(MarkdownCompletion.token(in: input as NSString, caret: input.utf16.count))
            let results = await provider.results(token, text: input)
            XCTAssertEqual(results.map(\.target), expected, input)
        }
    }
}

extension EditorCompletionTests {
    func testRefreshKeepsSelectionAndEscape() async throws {
        host()
        defer { cleanup() }
        let theme = AppearancePreferences.default.snapshot(for: .light)
        func refresh(_ revision: UInt64) {
            let source = EditorCompletionSource(library: nil, path: "", items: [], search: nil, revision: revision, metadataRevision: Int(revision))
            EditorCompletionController.configure(view, source: source, document: "test", theme: theme)
        }
        await completion.request?.value
        let popup = try XCTUnwrap(completion.panel)
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        refresh(2)
        await completion.request?.value
        XCTAssertTrue(popup === completion.panel)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, original + "ther]]")
        load(original)
        await completion.request?.value
        view.cancelOperation(nil)
        refresh(3)
        view.insertText("n", replacementRange: view.selectedRange())
        completion.changed(view.string)
        XCTAssertNil(completion.request)
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
    }

    func testLiveAndPresentationLifetime() async throws {
        host()
        defer { cleanup() }
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        view.setPresentation(.init(fileURL: root.appendingPathComponent("Note.md"), libraryRoot: root), theme: theme)
        XCTAssertNotNil(view.livePreview)
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.setPresentation(nil, theme: theme)
        XCTAssertNil(completion.panel)
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            load(original)
            await completion.request?.value
            XCTAssertNotNil(completion.panel)
            NotificationCenter.default.post(name: name, object: window)
            XCTAssertNil(completion.panel)
        }
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        let clip = try XCTUnwrap(view.enclosingScrollView?.contentView)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
        XCTAssertNil(completion.panel)
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.selectedRanges = [NSValue(range: NSRange(location: 0, length: 1)), NSValue(range: NSRange(location: 5, length: 1))]
        completion.selectionChanged()
        XCTAssertNil(completion.panel)
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.isEditable = false
        XCTAssertFalse(completion.handle(#selector(NSResponder.insertNewline(_:))))
        XCTAssertNil(completion.panel)
        view.isEditable = true
        load(original)
        await completion.request?.value
        let removed = completion
        XCTAssertNotNil(removed.panel)
        EditorCompletionController.configure(view, source: nil, document: "test", theme: theme)
        XCTAssertNil(view.completion)
        XCTAssertNil(removed.panel)
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: theme)
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.removeFromSuperview()
        XCTAssertNil(completion.panel)
    }
}

/// XCTest can deliver insertText even when the application isn't active.
/// Control the key state without activating the app or taking keyboard focus.
private final class CompletionHostWindow: NSWindow {
    var testKey = false
    override var isKeyWindow: Bool { testKey }
}

extension EditorCompletionTests: AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    func testLiveReaderCompletesDuplicateNotesAcrossAutosave() async throws {
        let workspace = try makeTempDirectory(prefix: "Completion")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Journal")
        let library = LibraryRecord(displayName: "Field Journal", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Today.md")
        let file = try writeUTF8("Today", to: id.relativePath, in: root)
        for folder in ["East", "West"] {
            try writeUTF8("# Aurora\n\n#travel #travel/japan", to: "\(folder)/Aurora.md", in: root)
        }
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving()
        store.scanLibrary(id: library.id)
        let loaded = await waitUntil {
            guard store.documentsByLibrary[library.id]?.count == 3 else { return false }
            return await (try? store.searchCoordinator.currentIndex()?.documentCount(for: library.id)) == 3
        }
        XCTAssertTrue(loaded)
        await openAndLoad(id, in: store)
        store.sourceEditor.beginEditing()
        let editing = await waitUntil { store.sourceEditor.isEditing }
        XCTAssertTrue(editing)
        let reader = ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
        let host = NSHostingView(rootView: reader.environment(AppSceneCoordinator()))
        let window = CompletionHostWindow(contentRect: NSRect(x: 50, y: 50, width: 850, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.alphaValue = 0
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(sourceView(host))
        XCTAssertNotNil(view.livePreview)
        XCTAssertTrue(window.makeFirstResponder(view))
        view.setSelectedRange(NSRange(location: 5, length: 0))
        let revision = store.documentCatalogRevision
        let metadata = store.searchIndexRevision
        for character in " See [[Aur" {
            if character == "r" {
                XCTAssertTrue(window.isVisible)
                XCTAssertNil(view.completion?.request)
                window.testKey = true
            }
            view.insertText(String(character), replacementRange: view.selectedRange())
            try await Task.sleep(for: .milliseconds(35))
            host.layoutSubtreeIfNeeded()
        }
        let controller = try XCTUnwrap(view.completion)
        await controller.request?.value
        let panel = try XCTUnwrap(controller.panel)
        XCTAssertTrue(panel.parent === window)
        XCTAssertEqual(suggestions(in: panel).map { $0.accessibilityLabel() }, ["Aurora.md, Field Journal › East", "Aurora.md, Field Journal › West"])
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        let saved = await waitUntil(timeout: 10) {
            store.documentCatalogRevision > revision && store.searchIndexRevision > metadata &&
                (try? String(contentsOf: file, encoding: .utf8)) == "Today See [[Aur"
        }
        XCTAssertTrue(saved, "catalog \(revision) → \(store.documentCatalogRevision), index \(metadata) → \(store.searchIndexRevision), state \(store.sourceEditor.session.saveState)")
        host.layoutSubtreeIfNeeded()
        await controller.request?.value
        XCTAssertTrue(controller.panel === panel)
        view.setSelectedRange(view.selectedRange())
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "Today See [[West/Aurora]]")
        XCTAssertNil(controller.panel)
        let beforeTag = store.tagInventoryRevision
        for character in " #tr" {
            view.insertText(String(character), replacementRange: view.selectedRange())
            try await Task.sleep(for: .milliseconds(30))
        }
        await controller.request?.value
        let tags = try XCTUnwrap(controller.panel)
        let indexed = await waitUntil(timeout: 10) {
            guard store.tagInventoryRevision > beforeTag, let index = await store.searchCoordinator.currentIndex() else { return false }
            return await (try? index.tagCounts(in: [library])["tr"]) == 1
        }
        XCTAssertTrue(indexed)
        host.layoutSubtreeIfNeeded()
        await controller.request?.value
        XCTAssertTrue(tags === controller.panel)
        XCTAssertEqual(suggestions(in: tags).map { $0.accessibilityLabel() }, ["#travel", "#travel/japan, Nested in #travel"])
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, "Today See [[West/Aurora]] #travel")
        // A complete tag is still suggested when it exists in another note.
        view.deleteBackward(nil)
        view.insertText("l", replacementRange: view.selectedRange())
        await controller.request?.value
        XCTAssertEqual(controller.panel?.contentView?.subviews.first?.accessibilityLabel(), "#travel")
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, "Today See [[West/Aurora]] #travel\n")
        for character in " See [[Au" {
            view.insertText(String(character), replacementRange: view.selectedRange())
            try await Task.sleep(for: .milliseconds(30))
            host.layoutSubtreeIfNeeded()
        }
        await controller.request?.value
        XCTAssertNotNil(controller.panel)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertNil(controller.panel)
    }
}

extension EditorCompletionTests {
    func testShortPopupKeepsPanelAcrossIdenticalRefresh() async throws {
        host()
        defer { cleanup() }
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let anchor = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
        completion.close()
        view.completion = EditorCompletionController(view: view, source: .buffer, document: "test", theme: theme) { screen in
            NSRect(x: screen.visibleFrame.minX, y: anchor.minY - 49, width: screen.visibleFrame.width, height: anchor.height + 98)
        }
        completion.changed(original)
        await completion.request?.value
        let first = try XCTUnwrap(completion.panel)
        XCTAssertEqual(first.contentView?.subviews.count, 1)
        let source = EditorCompletionSource(library: nil, path: "", items: [], search: nil, revision: 1, metadataRevision: 1)
        EditorCompletionController.configure(view, source: source, document: "test", theme: theme)
        await completion.request?.value
        XCTAssertTrue(first === completion.panel)
    }

    func testRefreshFollowsNoteLabelAndRejectsRedirectedHeading() async throws {
        host()
        defer { cleanup() }
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Test", rootPath: root.path)
        let database = root.appendingPathComponent("index.sqlite")
        let index = try SearchIndex(databaseURL: database)
        let search = SearchIndexCoordinator(databaseURL: database, initialIndex: index)
        func configure(_ paths: [String], _ revision: UInt64) {
            let items = paths.map { item($0, in: library, size: 10) }
            let source = EditorCompletionSource(library: library, path: "Current.md", items: items,
                                                search: search, revision: revision, metadataRevision: 1)
            EditorCompletionController.configure(view, source: source, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        }
        for path in ["B/Note.md", "C/Note.md"] {
            try writeUTF8("# Same", to: path, in: root)
            try await index.upsert(SearchRecord(libraryID: library.id, relativePath: path, revision: "1", title: path,
                                                headings: ["Same"], body: "", outboundLinks: []))
        }
        configure(["B/Note.md", "D.md"], 1)
        load("[[")
        await completion.request?.value
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        configure(["A.md", "B/Note.md", "D.md"], 2)
        await completion.request?.value
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "[[D]]")
        load("[[Note#")
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        configure(["C/Note.md"], 3)
        await completion.request?.value
        XCTAssertNil(completion.panel)
        XCTAssertEqual(view.string, "[[Note#")
    }
}

extension EditorCompletionTests {
    /// Follow every suggestion in Read. A link can also move the caret in the
    /// same note, so check where that lands too.
    func testHeadingSuggestionsOpenTheVisibleHeading() async throws {
        let source = """
        🪐 Départ

        ## Line 1<br>Line 2

        ## Plan %% draft %%

        %%
        ## Secret

        ## Route
        %%

        ## Route

        First

        ## Route

        Second

        ## Fee %% was 5 %% list

        ## Copy<BR/>that

        ## Copy that
        """
        for vault in [true, false] {
            let workspace = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            if vault { try writeUTF8("{}", to: ".obsidian/app.json", in: root) }
            let target = DocumentID(libraryID: library.id, relativePath: "Target.md")
            try writeUTF8(source, to: "Target.md", in: root)
            try writeUTF8("Start", to: "Source.md", in: root)
            let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Profile"), libraries: [library])
            defer { store.shutdownMonitoring() }
            let item = DocumentItem(id: target, title: "Target", fileName: "Target.md", relativePath: "Target.md", directoryPath: "",
                                    format: .markdown, fileSize: 1, modifiedAt: nil)
            func rows(_ input: String, path: String) async throws -> [CompletionRow] {
                let provider = EditorCompletionProvider(.init(library: library, path: path, items: [item], search: nil, revision: 1, metadataRevision: 1))
                var found = [CompletionRow]()
                // The popup shows six at a time, so look for each heading by name.
                for query in ["Line", "Plan", "Secret", "Route", "Fee", "Copy"] {
                    let text = input + query
                    let token = try XCTUnwrap(MarkdownCompletion.token(in: text as NSString, caret: text.utf16.count))
                    found += await provider.results(token, text: text)
                }
                return found
            }
            let other = try await rows("[[Target#", path: "Source.md")
            let local = try await rows(source + "\n\n[[#", path: "Target.md")
            XCTAssertEqual(local.map(\.target), other.map(\.target))
            XCTAssertEqual(other.map(\.target), vault
                ? ["Line 1 Line 2", "Plan", "Route", "route-1", "Fee list", "Copy that", "copy-that-1"]
                : ["Line 1 Line 2", "Plan %% draft %%", "Secret", "Route", "route-1", "route-2", "Fee %% was 5 %% list", "Copy that", "copy-that-1"])

            store.openDocument(target)
            await flushDocumentWork(store)
            let outline = try XCTUnwrap(store.loadedDocument?.outline)
            XCTAssertEqual(outline.count, other.count)
            for (heading, row) in zip(outline, other) {
                store.openDocument(DocumentID(libraryID: library.id, relativePath: "Source.md"))
                await flushDocumentWork(store)
                store.openLinkedDocument(target, fragment: row.target)
                await flushDocumentWork(store)
                XCTAssertEqual(store.loadedDocument?.id, target, row.target)
                guard case .headingSlug(let slug) = store.pendingScrollTarget else {
                    XCTFail("\(row.target) opened at \(String(describing: store.pendingScrollTarget))")
                    continue
                }
                XCTAssertEqual(store.renderedDocument?.heading(forSlug: slug)?.outline.index, heading.index, row.target)
                XCTAssertNil(store.banners.statusBanner, row.target)
            }

            store.sourceEditor.beginEditing()
            for _ in 0..<200 where !store.sourceEditor.isEditing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.sourceEditor.isEditing)
            let lines = vault ? ["## Line", "## Plan", "## Route\n\nFirst", "## Route\n\nSecond", "## Fee", "## Copy<", "## Copy that"]
                : ["## Line", "## Plan", "## Secret", "## Route\n%%", "## Route\n\nFirst", "## Route\n\nSecond", "## Fee", "## Copy<", "## Copy that"]
            for (line, row) in zip(lines, local) {
                store.followHeading(row.target)
                XCTAssertEqual(store.sourceEditor.selection.nsRange.location, (source as NSString).range(of: line).location, row.target)
            }
            store.banners.dismissBanner()
            for (line, heading) in zip(lines, outline) {
                store.jumpToHeading(heading)
                XCTAssertEqual(store.sourceEditor.selection.nsRange.location, (source as NSString).range(of: line).location, heading.title)
                XCTAssertNil(store.banners.statusBanner, heading.title)
            }
        }
    }

    func testReaderHeadingsStartAtTheirSourceLine() {
        let source = "🪐\r\n%% 🦊 %%## Plan %% draft %%\r\n%%\r\n## Secret\r\n%%\r\n## Next<br>step\r\n"
        let headings = SourceHeadingExtractor.readerHeadings(in: source, dialect: MarkdownDialect(hidesComments: true))
        XCTAssertEqual(headings.map(\.title), ["Plan", "Next step"])
        XCTAssertEqual(headings.map(\.utf16Range.location), ["%% 🦊", "## Next"].map { (source as NSString).range(of: $0).location })
        let plain = SourceHeadingExtractor.readerHeadings(in: source, dialect: MarkdownDialect())
        XCTAssertEqual(plain.map(\.title), ["Secret", "Next step"])
    }

    func testLocalSuggestionsAndNavigationShareSetextNumbering() async throws {
        let text = "Plan\n====\n\n## Plan\n\n## Finish\n\n[[#"
        let provider = EditorCompletionProvider(.buffer)
        let token = try XCTUnwrap(MarkdownCompletion.token(in: text as NSString, caret: text.utf16.count))
        let rows = await provider.results(token, text: text)
        XCTAssertEqual(rows.map(\.target), ["Plan", "plan-1", "Finish"])
        let headings = SourceHeadingExtractor.readerHeadings(in: text, dialect: MarkdownDialect())
        XCTAssertEqual(SourceHeadingExtractor.resolve("Plan", in: headings)?.utf16Range.location, 0)
        XCTAssertEqual(SourceHeadingExtractor.resolve("plan-1", in: headings)?.utf16Range.location, (text as NSString).range(of: "## Plan").location)
        XCTAssertEqual(SourceHeadingExtractor.extractMarkdownHeadings(from: text).map(\.title), ["Plan", "Finish"])
    }

    func testSetextNumberingExcludesRulesFrontMatterAndCode() {
        let source = "---\r\ntitle: Plan\r\n---\r\n\r\n```\r\nPlan\r\n====\r\n```\r\n\r\n---\r\n\r\n🪐 Plan\r\n----\r\n## Plan"
        let headings = SourceHeadingExtractor.readerHeadings(in: source, dialect: MarkdownDialect())
        XCTAssertEqual(headings.map(\.title), ["🪐 Plan", "Plan"])
        XCTAssertEqual(headings.map(\.level), [2, 2])
        XCTAssertEqual(headings.map(\.utf16Range.location), ["🪐", "## Plan"].map { (source as NSString).range(of: $0).location })
    }

    func testSetextPreflightSkipsRulesFencesAndIndentedMarkers() {
        let examples = "Text\n\n---\n\n```md\nTitle\n===\n```\n\n~~~\nTitle\n---\n~~~\nText\n    ===\nText\n\t---\n"
        let lines = UTF16TextUtilities.splitLines(String(repeating: examples, count: 100)).lines
        XCTAssertFalse(SourceHeadingExtractor.hasSetextCandidate(lines[...]))
        let heading = "First line\n    ===\nSecond line\n   ==="
        XCTAssertTrue(SourceHeadingExtractor.hasSetextCandidate(UTF16TextUtilities.splitLines(heading).lines[...]))
        let entries = SourceHeadingExtractor.readerHeadings(in: heading, dialect: MarkdownDialect())
        XCTAssertEqual(entries.map(\.title), ["First line === Second line"])
        XCTAssertEqual(SourceHeadingExtractor.resolve("first-line-second-line", in: entries)?.index, 0)
    }

    func testSetextAfterDedentingFromListFenceMatchesReader() {
        let source = "- item\n\n  ```\n  code\n\nHeading\n==="
        let headings = SourceHeadingExtractor.readerHeadings(in: source, dialect: MarkdownDialect())
        XCTAssertEqual(headings.map(\.title), ["Heading"])
        XCTAssertEqual(headings.map(\.title), DocumentLoader.preview(source, path: "Example.md", in: nil).outline.map(\.title))
        XCTAssertEqual(SourceHeadingExtractor.resolve("heading", in: headings)?.utf16Range.location,
                       (source as NSString).range(of: "Heading").location)

        let topLevel = "  ```\n  code\n\nHeading\n==="
        XCTAssertFalse(SourceHeadingExtractor.hasSetextCandidate(UTF16TextUtilities.splitLines(topLevel).lines[...]))
        XCTAssertTrue(SourceHeadingExtractor.readerHeadings(in: topLevel, dialect: MarkdownDialect()).isEmpty)
    }

    func testHeadingCodeKeepsLiteralLinkSyntax() {
        let source = "## `[label](url)`\n\n## [**label**](url)\n\n## ``[a__b](url)``"
        let headings = SourceHeadingExtractor.readerHeadings(in: source, dialect: MarkdownDialect())
        XCTAssertEqual(headings.map(\.title), ["[label](url)", "label", "[a__b](url)"])
        XCTAssertEqual(headings.map(\.title), DocumentLoader.preview(source, path: "Example.md", in: nil).outline.map(\.title))
        XCTAssertEqual(SourceHeadingExtractor.resolve("labelurl", in: headings)?.index, 0)
        XCTAssertEqual(SourceHeadingExtractor.resolve("label", in: headings)?.index, 1)
    }

    func testCodeSpanHeadingPreservesLiteralEmphasisMarkers() {
        let source = "## `a__b`\n\n## ab\n\n## __Bold__ and ``a**b``"
        let headings = SourceHeadingExtractor.readerHeadings(in: source, dialect: MarkdownDialect())
        XCTAssertEqual(headings.map(\.title), ["a__b", "ab", "Bold and a**b"])
        let outline = DocumentLoader.preview(source, path: "Example.md", in: nil).outline
        XCTAssertEqual(outline.map(\.slug), ["a-b", "ab", "bold-and-ab"])
        XCTAssertEqual(headings.map(\.title), outline.map(\.title))
        XCTAssertEqual(SourceHeadingExtractor.resolve("a-b", in: headings)?.index, 0)
        XCTAssertEqual(SourceHeadingExtractor.resolve("ab", in: headings)?.index, 1)
    }

    func testBreaksInHeadingTitlesMatchTheReader() async throws {
        let source = """
        ## Use `<br>` here

        ## <br> Plan

        ## Next <br>

        ## <br>

        ## Literal \\<br> tag

        ## Code ``a ` <br>`` then<br>text

        ## Rate `100%%` now
        """
        for vault in [true, false] {
            let workspace = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            if vault { try writeUTF8("{}", to: ".obsidian/app.json", in: root) }
            try writeUTF8(source, to: "Target.md", in: root)
            let target = DocumentID(libraryID: library.id, relativePath: "Target.md")
            let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Profile"), libraries: [library])
            defer { store.shutdownMonitoring() }
            store.openDocument(target)
            await flushDocumentWork(store)
            let outline = try XCTUnwrap(store.loadedDocument?.outline)
            XCTAssertEqual(outline.count, 7)
            let entries = SourceHeadingExtractor.readerHeadings(in: source, dialect: MarkdownDialect(hidesComments: vault))
            XCTAssertEqual(entries.map { OutlineHeading.makeSlug(from: $0.title) }, outline.map { OutlineHeading.makeSlug(from: $0.title) })
            XCTAssertEqual(Array(entries.map(\.title).prefix(4)), ["Use <br> here", "Plan", "Next", "Untitled Heading"])

            let provider = EditorCompletionProvider(.init(library: library, path: "Source.md", items: [item("Target.md", in: library)],
                                                          search: nil, revision: 1, metadataRevision: 1))
            let local = EditorCompletionProvider(.init(library: library, path: "Target.md", items: [], search: nil, revision: 1, metadataRevision: 1))
            store.sourceEditor.beginEditing()
            for _ in 0..<200 where !store.sourceEditor.isEditing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.sourceEditor.isEditing)
            let lines = source.components(separatedBy: "\n\n")
            for (query, heading) in zip(["Use", "Plan", "Next", "Untitled", "Literal", "Code", "Rate"], outline) {
                let other = try await rows("[[Target#" + query, from: provider)
                let same = try await rows(source + "\n\n[[#" + query, from: local)
                XCTAssertEqual(other.count, 1, query)
                XCTAssertEqual(same.map(\.target), other.map(\.target), query)
                let row = try XCTUnwrap(other.first)
                XCTAssertEqual(OutlineHeading.makeSlug(from: row.target), heading.slug)
                let start = (source as NSString).range(of: lines[heading.index] + (heading.index < 6 ? "\n" : "")).location
                store.followHeading(row.target)
                XCTAssertEqual(store.sourceEditor.selection.nsRange.location, start, query)
                store.sourceEditor.selection = EditorSelection()
                store.jumpToHeading(heading)
                XCTAssertEqual(store.sourceEditor.selection.nsRange.location, start, query)
                XCTAssertNil(store.banners.statusBanner, query)
            }
        }
    }

    func testHeadingSuggestionsStayInTheLibrary() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        for path in ["Private/Secret.md", "Plan.md"] { try writeUTF8("## Tokyo", to: path, in: root) }
        try writeUTF8("## Tokyo", to: "Outside.md", in: workspace)
        for (name, target) in [("Link.md", "Private/Secret.md"), ("Away.md", "../Outside.md")] {
            try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: target)
        }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["Private"], rootIdentity: LibraryRootIdentity.capture(at: root))
        let items = ["Plan.md", "Link.md", "Away.md"].map { item($0, in: library) }
        func provider() -> EditorCompletionProvider {
            EditorCompletionProvider(.init(library: library, path: "Source.md", items: items, search: nil, revision: 1, metadataRevision: 1))
        }
        let plan = try await rows("[[Plan#", from: provider())
        XCTAssertEqual(plan.map(\.target), ["Tokyo"])
        for name in ["Link", "Away"] {
            let found = try await rows("[[\(name)#", from: provider())
            XCTAssertEqual(found, [], name)
        }

        // The file moved to iCloud after the last scan.
        let remote = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) })
        let cloud = try await ICloudDrive.$current.withValue(remote) { try await rows("[[Plan#", from: provider()) }
        XCTAssertEqual(cloud, [])

        // Another folder now has the library's path.
        try FileManager.default.moveItem(at: root, to: workspace.appendingPathComponent("Moved"))
        try writeUTF8("## Tokyo", to: "Plan.md", in: root)
        let replaced = try await rows("[[Plan#", from: provider())
        XCTAssertEqual(replaced, [])
    }

    func testHeadingsReloadWhenTheirNoteChanges() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("## Tokyo", to: "Plan.md", in: root)
        func source(size: Int64, date: Date = .distantPast, _ revision: UInt64) -> EditorCompletionSource {
            .init(library: library, path: "Source.md", items: [item("Plan.md", in: library, size: size, modifiedAt: date)],
                  search: nil, revision: revision, metadataRevision: Int(revision))
        }
        let provider = EditorCompletionProvider(source(size: 8, 1))
        let first = try await rows("[[Plan#", from: provider)
        XCTAssertEqual(first.map(\.target), ["Tokyo"])
        try writeUTF8("## Osaka", to: "Plan.md", in: root)
        // A new revision alone, such as after saving Source.md, keeps the cache.
        let kept = try await rows("[[Plan#", from: provider, snapshot: source(size: 8, 2))
        XCTAssertEqual(kept.map(\.target), ["Tokyo"])
        let changed = try await rows("[[Plan#", from: provider, snapshot: source(size: 8, date: .now, 3))
        XCTAssertEqual(changed.map(\.target), ["Osaka"])
    }

    func testScannedHeadingsReloadOnlyWithTheirRevision() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let plan = item("Plan.md", in: library, size: 8)
        func source(planRevision: String, _ revision: UInt64) -> EditorCompletionSource {
            let document = DocumentSnapshot(item: plan, revision: planRevision, filesystemIdentity: nil)
            return .init(library: library, path: "Source.md", items: [plan], search: nil, revision: revision, metadataRevision: Int(revision),
                         inventoryRevision: 1, snapshot: LibrarySnapshot(libraryID: library.id, rootPath: root.path, documents: [plan.id: document]))
        }
        try writeUTF8("## Tokyo", to: "Plan.md", in: root)
        let provider = EditorCompletionProvider(source(planRevision: "tokyo", 1))
        let first = try await rows("[[Plan#", from: provider)
        XCTAssertEqual(first.map(\.target), ["Tokyo"])
        try writeUTF8("## Osaka", to: "Plan.md", in: root)
        let kept = try await rows("[[Plan#", from: provider, snapshot: source(planRevision: "tokyo", 2))
        XCTAssertEqual(kept.map(\.target), ["Tokyo"])
        // The size and date stay the same. Only the scanned revision changes.
        let changed = try await rows("[[Plan#", from: provider, snapshot: source(planRevision: "osaka", 3))
        XCTAssertEqual(changed.map(\.target), ["Osaka"])
    }

    private func item(
        _ path: String, in library: LibraryRecord, size: Int64 = 1, modifiedAt: Date? = nil, format: DocumentFormat = .markdown
    ) -> DocumentItem {
        DocumentItem(id: DocumentID(libraryID: library.id, relativePath: path), title: path, fileName: (path as NSString).lastPathComponent,
                     relativePath: path, directoryPath: (path as NSString).deletingLastPathComponent, format: format, fileSize: size,
                     modifiedAt: modifiedAt)
    }

    private func rows(_ text: String, from provider: EditorCompletionProvider, snapshot: EditorCompletionSource? = nil) async throws -> [CompletionRow] {
        let token = try XCTUnwrap(MarkdownCompletion.token(in: text as NSString, caret: text.utf16.count))
        return await provider.results(token, text: text, snapshot: snapshot)
    }
}

extension EditorCompletionTests {
    /// A long shared path can't fit at 280 points. Each row must still show the
    /// folder that tells it apart, and say the whole path to VoiceOver.
    func testDuplicateNotesKeepTheirFolderAtEveryWidth() async throws {
        host()
        defer { cleanup() }
        let library = LibraryRecord(displayName: "Northlight", rootPath: "/tmp/Northlight")
        let tail = "Expeditions/2027"
        let paths = ["\(tail)/Iceland/Photography/Aurora.md", "\(tail)/North/Photography/Aurora.md", "Aurora Notes.md"]
        let items = paths.map { item($0, in: library, size: 10) }
        let source = EditorCompletionSource(library: library, path: "Today.md", items: items, search: nil, revision: 1, metadataRevision: 1,
                                            libraryLabel: "Northlight", locations: DocumentLocations([library.id: items]))
        EditorCompletionController.configure(view, source: source, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        for width in [280.0, 700] {
            window.setContentSize(NSSize(width: width, height: 320))
            view.frame = try XCTUnwrap(window.contentView).bounds
            load("[[Aur")
            await completion.request?.value
            let panel = try XCTUnwrap(completion.panel)
            let rows = suggestions(in: panel)
            XCTAssertEqual(rows.map { $0.accessibilityLabel() }, [
                "Aurora Notes.md, Northlight",
                "Aurora.md, Northlight › Expeditions › 2027 › Iceland › Photography",
                "Aurora.md, Northlight › Expeditions › 2027 › North › Photography"
            ])
            if width == 280 {
                XCTAssertEqual(rows.map(\.visibleDetail), ["Northlight", "Northlight › Iceland", "Northlight › North"])
            } else {
                XCTAssertEqual(rows.last?.visibleDetail, "Northlight › Expeditions › 2027 › North › Photography")
            }
            let editor = window.convertToScreen(view.convert(view.visibleRect, to: nil))
            XCTAssertGreaterThanOrEqual(panel.frame.minX, editor.minX + 12)
            XCTAssertLessThanOrEqual(panel.frame.maxX, editor.maxX - 12)
            for row in rows {
                for label in row.subviews { XCTAssertTrue(row.bounds.contains(label.frame), "\(width) \(label.frame)") }
                let detail = try XCTUnwrap(row.visibleDetail)
                let label = try XCTUnwrap(row.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == detail }, "\(width) \(detail)")
                XCTAssertFalse(label.isHidden)
                XCTAssertGreaterThan(label.frame.height, 0)
                XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width - 1, "\(width) \(detail)")
            }
        }
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "[[Iceland/Photography/Aurora]]")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "[[Aur")
    }

    func testOpenRowsFollowLocationChangesAndSkipSlivers() async throws {
        host()
        defer { cleanup() }
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let library = LibraryRecord(displayName: "Northlight", rootPath: "/tmp/Northlight")
        let long = "Expeditions/2027/Iceland/Photography/Field team"
        var items = [item("Aurora A.md", in: library, size: 10), item("\(long)/Aurora.md", in: library, size: 10)]
        func configure(_ label: String, _ revision: UInt64) {
            let source = EditorCompletionSource(library: library, path: "Today.md", items: items, search: nil, revision: revision, metadataRevision: 1,
                                                libraryLabel: label, locations: DocumentLocations([library.id: items]))
            EditorCompletionController.configure(view, source: source, document: "test", theme: theme)
        }
        configure("Northlight", 1)
        load("[[Aur")
        await completion.request?.value
        let first = try XCTUnwrap(completion.panel)
        XCTAssertEqual(suggestions(in: first).last?.visibleDetail, "Northlight › Field team")
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        configure("Northlight", 2)
        await completion.request?.value
        XCTAssertTrue(first === completion.panel)
        // Suggestions stay the same, but the copy makes another folder matter.
        items.append(item("Expeditions/2027/North/Photography/Field team/Aurora.html", in: library, size: 10, format: .html))
        configure("Northlight", 3)
        await completion.request?.value
        XCTAssertEqual(suggestions(in: completion.panel).last?.visibleDetail, "Northlight › Iceland")
        configure("Trips/Northlight", 3)
        await completion.request?.value
        XCTAssertEqual(suggestions(in: completion.panel).first?.visibleDetail, "Trips/Northlight")
        XCTAssertEqual(suggestions(in: completion.panel).map { $0.isAccessibilitySelected() }, [false, true])

        completion.close()
        let editor = window.convertToScreen(view.convert(view.visibleRect, to: nil))
        view.completion = EditorCompletionController(view: view, source: .buffer, document: "test", theme: theme) { screen in
            NSRect(x: editor.minX, y: screen.visibleFrame.minY, width: 75, height: screen.visibleFrame.height)
        }
        load(original)
        await completion.request?.value
        XCTAssertNil(completion.panel)
    }

    func testKeysAreExplainedAndEscapeSurvivesAutosave() async throws {
        host()
        defer { cleanup() }
        await completion.request?.value
        let help = try XCTUnwrap(completion.panel?.contentView?.accessibilityHelp())
        for instruction in ["arrow keys to choose", "Return or Tab to insert", "Escape to dismiss"] {
            XCTAssertTrue(help.contains(instruction), help)
        }
        XCTAssertTrue(try XCTUnwrap(hint(in: completion.panel)).contains("↩ or ⇥ Insert     esc Dismiss"))
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, original + "ne]]")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, original)
        load(original)
        await completion.request?.value
        view.cancelOperation(nil)
        XCTAssertNil(completion.panel)
        let saved = EditorCompletionSource(library: nil, path: "", items: [], search: nil, revision: 9, metadataRevision: 9)
        EditorCompletionController.configure(view, source: saved, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        await completion.request?.value
        view.insertText("n", replacementRange: view.selectedRange())
        completion.changed(view.string)
        await completion.request?.value
        XCTAssertNil(completion.panel)
        XCTAssertEqual(view.string, original + "n")
    }

    func testNestedTagNamesItsParentAndClicksReachTheRow() async throws {
        host()
        defer { cleanup() }
        let library = LibraryRecord(displayName: "Northlight", rootPath: "/tmp/Northlight")
        let source = EditorCompletionSource(library: library, path: "Today.md", items: [], search: nil, revision: 1, metadataRevision: 1)
        EditorCompletionController.configure(view, source: source, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        let start = "#trip #trip/north #trips\n\nGo #tri"
        load(start)
        await completion.request?.value
        let rows = suggestions(in: completion.panel)
        XCTAssertEqual(rows.map { $0.accessibilityLabel() }, ["#trip", "#trip/north, Nested in #trip", "#trips"])
        XCTAssertEqual(rows.map(\.visibleDetail), [nil, "Nested in #trip", nil])
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(rows.map { $0.isAccessibilitySelected() }, [false, true, false])
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "#trip #trip/north #trips\n\nGo #trip/north")
        view.undoManager?.undo()
        XCTAssertEqual(view.string, start)
        load(start)
        await completion.request?.value
        let last = try XCTUnwrap(suggestions(in: completion.panel).last)
        let title = try XCTUnwrap(last.subviews.first { ($0 as? NSTextField)?.stringValue == "#trips" })
        let point = last.convert(NSPoint(x: title.frame.midX, y: title.frame.midY), to: last.superview)
        XCTAssertTrue(last.hitTest(point) === last)
        last.performClick(nil)
        XCTAssertEqual(view.string, "#trip #trip/north #trips\n\nGo #trips")
    }
}
