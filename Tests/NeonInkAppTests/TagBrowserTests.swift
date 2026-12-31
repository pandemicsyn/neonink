import AppKit
import Combine
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

@MainActor final class TagBrowserTests: XCTestCase {
    func testKeyboardAndSparseFilter() {
        let model = TagBrowserModel()
        model.tree = TagTree(["a": [], "a/b": [], "a/b/c": [], "a-b": [], "z": []])
        model.updateRows()
        XCTAssertEqual(model.rows, ["a", "a-b", "z"])
        model.navigate(.rightArrow)
        model.navigate(.rightArrow)
        XCTAssertEqual(model.selected, "a/b")
        model.navigate(.rightArrow)
        model.navigate(.downArrow)
        XCTAssertEqual(model.selected, "a/b/c")
        model.navigate(.leftArrow)
        model.navigate(.leftArrow)
        XCTAssertEqual(model.rows, ["a", "a/b", "a-b", "z"])
        model.toggle("a")
        XCTAssertEqual(model.selected, "a")
        model.filter = "#B/C"
        XCTAssertEqual(model.rows, ["a/b/c"])
        model.filter = ""
        XCTAssertEqual(model.selected, "a/b/c")
        XCTAssertTrue(model.expanded.isSuperset(of: ["a", "a/b"]))
        model.filter = "absent"
        XCTAssertNil(model.selected)
        model.filter = ""
        model.navigate(.upArrow)
        XCTAssertEqual(model.selected, "a")
    }

    func testHostedBrowserRefreshScopeAndOpen() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // Only this test's own scans and rebuild may change the tags.
        let store = AppStore(
            persistence: PersistenceStore(fileURL: root.appendingPathComponent("Profile/state.json")),
            changeMonitor: LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false), autoLaunchRestore: false
        )
        defer { store.shutdownMonitoring() }
        func add(_ name: String, notes: [String: String]) async throws -> LibraryRecord {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for (file, body) in notes {
                try body.write(to: folder.appendingPathComponent(file + ".md"), atomically: true, encoding: .utf8)
            }
            let revision = store.tagInventoryRevision
            let library = try XCTUnwrap(store.addLibrary(url: folder))
            try await wait { store.tagInventoryRevision > revision }
            return library
        }
        let first = try await add("Field Notes", notes: [
            "Blue hour": "---\ntags: [travel/iceland, photography]\n---\n#travel/iceland/winter #travel/norway",
            "Coastal walks": "#travel/iceland #outdoors",
            "Light kit": "#photography #gear",
            "Westfjords": "#travel/iceland #travel/iceland/summer",
            "Sketchbook": "#art/ink #ideas"
        ])
        let second = try await add("Studio", notes: [
            "Blue hour": "#travel/iceland #photography",
            "Route map": "#travel/norway #planning"
        ])
        let original = DocumentID(libraryID: first.id, relativePath: "Sketchbook.md")
        store.openDocument(original)
        try await wait { store.currentDocumentID == original }
        store.showsTagBrowser = true
        let model = TagBrowserModel()
        let host = NSHostingView(rootView: TagBrowser(store: store, model: model))
        let rect = NSRect(x: 0, y: 0, width: 740, height: 480)
        let window = BrowserHostWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.frame = rect
        host.layoutSubtreeIfNeeded()
        try await wait { model.tree.documents["travel"]?.count == 5 }
        try await wait { model.tagsInOpenNote == ["art/ink", "ideas"] }
        XCTAssertEqual(model.tree.documents["art"], [original])
        XCTAssertFalse(model.tagsInOpenNote.contains("art"))
        model.toggle("travel")
        model.select("travel/iceland")
        model.toggle("travel/iceland")
        XCTAssertEqual(model.matches.count, 4)
        let target = try XCTUnwrap(model.matches.first { $0.libraryID == second.id })
        model.scope = second.id
        try await wait { model.matches == [target] }
        model.navigate(.leftArrow)
        XCTAssertEqual(model.selected, "travel")
        model.scope = nil
        try await wait { model.rows.contains("travel/iceland/winter") }
        model.select("travel/iceland")
        // Rename needs no selected note. Escape leaves the browser as it was.
        // Send the key through the window because the focused control sees it first.
        XCTAssertNil(model.document)
        window.alphaValue = 0
        window.orderFront(nil)
        publishAccessibility()
        let rows = model.rows
        var sheetsShown = 0
        let sheets = NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification, object: window).sink { _ in sheetsShown += 1 }
        defer { sheets.cancel() }
        func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], in target: NSWindow? = nil) throws {
            let target = target ?? window
            target.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: target.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code
            )))
        }
        func renameThenEscape(_ place: String) async throws {
            let document = model.document
            try press("\r", 36, .option)
            try await wait { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            let content = try XCTUnwrap(sheet.contentView)
            var texts: [String] = []
            try await wait {
                content.layoutSubtreeIfNeeded()
                texts = accessibilityStaticText(under: content)
                return texts.contains("Rename Tag")
            }
            XCTAssertEqual(texts.filter { $0.hasPrefix("#") }, ["#travel/iceland"], place)
            try press("\u{1b}", 53, in: sheet)
            try await wait { window.attachedSheet == nil }
            XCTAssertEqual(model.document, document, place)
            XCTAssertEqual(model.selected, "travel/iceland", place)
        }
        func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
            view as? T ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        let filter = try XCTUnwrap(find(NSTextField.self, in: host))
        XCTAssertTrue(window.makeFirstResponder(filter))
        try await wait { filter.currentEditor() != nil }
        try await renameThenEscape("filter")
        // The filter gets its focus back.
        try await wait { filter.currentEditor() != nil }
        // Prove the tags have focus: the arrows change the selected tag.
        try press("\u{f701}", 125, [.function, .numericPad])
        try await wait { filter.currentEditor() == nil }
        try press("\u{f700}", 126, [.function, .numericPad])
        try await wait { model.selected == "travel" }
        try press("\u{f701}", 125, [.function, .numericPad])
        try await wait { model.selected == "travel/iceland" }
        try await renameThenEscape("tags")
        XCTAssertNil(model.document)
        for flags in [NSEvent.ModifierFlags.shift, .control] {
            // Moving to the notes happens before the key returns. A sheet would open later, so count those below.
            try press("\r", 36, flags)
            XCTAssertNil(model.document)
        }
        // Return still moves to the notes, where Rename works too.
        try press("\r", 36)
        try await wait { model.document != nil }
        XCTAssertNil(window.attachedSheet)
        XCTAssertEqual(model.document, model.matches.first)
        try await wait { window.firstResponder is NSTableView }
        XCTAssertNil(window.attachedSheet)
        try await renameThenEscape("notes")
        // One each from the filter, the tags and the notes. The other Returns opened none.
        XCTAssertEqual(sheetsShown, 3)
        // The notes list gets the keyboard back: the arrows move between notes, not tags.
        try await wait { window.firstResponder is NSTableView }
        let next = try XCTUnwrap(model.matches.dropFirst().first)
        try press("\u{f701}", 125, [.function, .numericPad])
        try await wait { model.document == next }
        XCTAssertEqual(model.selected, "travel/iceland")
        model.document = nil
        XCTAssertEqual(model.filter, "")
        XCTAssertTrue(store.showsTagBrowser)
        XCTAssertEqual(model.selected, "travel/iceland")
        XCTAssertEqual(model.rows, rows)
        XCTAssertNil(model.scope)
        let untouched = try String(contentsOf: root.appendingPathComponent("Studio/Blue hour.md"), encoding: .utf8)
        XCTAssertEqual(untouched, "#travel/iceland #photography")
        XCTAssertEqual(target.fileName, "Blue hour.md")
        model.document = target
        // Only a rebuild that read the folder again can find this tag.
        XCTAssertNil(model.tree.documents["dawn"])
        try "#travel/norway #planning #dawn".write(to: root.appendingPathComponent("Studio/Route map.md"), atomically: true, encoding: .utf8)
        let revision = store.tagInventoryRevision
        store.rebuildSearchIndex()
        try await wait { store.tagInventoryRevision > revision && model.loaded == model.key(store) && !store.isRebuildingSearchIndex }
        XCTAssertEqual(store.searchState, .idle)
        XCTAssertEqual(model.tree.documents["dawn"], [DocumentID(libraryID: second.id, relativePath: "Route map.md")])
        XCTAssertEqual(model.selected, "travel/iceland")
        XCTAssertEqual(model.document, target)
        XCTAssertEqual(store.currentDocumentID, original)
        model.scope = first.id
        model.open(target, store: store)
        XCTAssertTrue(store.showsTagBrowser)
        try await wait { model.matches.count == 3 }
        store.offlineLibraryIDs.insert(first.id)
        try await wait { model.rows.isEmpty }
        model.scope = nil
        try await wait { model.tree.documents["travel/iceland"] == [target] }
        model.select("travel/iceland")
        model.open(target, store: store)
        XCTAssertFalse(store.showsTagBrowser)
        try await wait { store.loadedDocument?.id == target && !store.hasPendingReaderOpen }
        store.sourceEditor.beginEditing()
        try await wait { store.sourceEditor.isEditing }
        store.sourceEditor.text = "Unsaved edits"
        store.resumeTestDraft(at: .library(second.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        draft.buffer.text = "Keep these notes"
        store.showsTagBrowser = true
        model.open(target, store: store)
        XCTAssertNil(store.noteDrafts.active)
        XCTAssertTrue(store.noteDrafts.items.contains { $0.id == draft.id && $0.buffer.text == "Keep these notes" })
        XCTAssertFalse(store.hasPendingReaderOpen)
        XCTAssertTrue(store.sourceEditor.isEditing)
        XCTAssertEqual(store.sourceEditor.text, "Unsaved edits")
        store.openWhatsNew()
        store.focusedLibraryItem = LibraryTarget(id: original, folder: false)
        store.showsTagBrowser = true
        model.open(target, store: store)
        XCTAssertFalse(store.isPresentingWhatsNew)
        XCTAssertNil(store.focusedLibraryItem)
        XCTAssertEqual(store.loadedDocument?.id, target)
    }

    func testTagChoicesKeepExactMatchesFirstAndOfferCreationWithoutRepeatingTags() {
        let options = NoteTagOptions(available: ["air", "sea", "travel", "travel/iceland", "travel/north", "trip"], existing: ["sea"])
        XCTAssertEqual(options.suggestions("  #TRAVEL ").rows.map(\.name), ["travel", "travel/iceland", "travel/north"])
        XCTAssertEqual(options.suggestions("tr").rows, [
            .init(name: "travel"), .init(name: "travel/iceland"), .init(name: "travel/north"), .init(name: "tr", isNew: true)
        ])
        XCTAssertEqual(options.suggestions("travel/").rows.map(\.name), ["travel/iceland", "travel/north"])
        XCTAssertEqual(options.suggestions(" #Côte ").rows, [.init(name: "Côte", isNew: true)])
        XCTAssertEqual(options.suggestions("#SEA").hint, "This note already has #SEA.")
        XCTAssertTrue(options.suggestions("two words").rows.isEmpty)
        XCTAssertTrue(options.suggestions("##ice").rows.isEmpty)
        XCTAssertEqual(options.suggestions("").rows.map(\.name), ["air", "travel", "travel/iceland", "travel/north"])
    }

    func testExplicitTagFromAllLibrariesWinsOverLocalPartialMatch() async {
        let options = await NoteTagOptions.load(source: .buffer, text: "#trip/north", including: "tri")
        XCTAssertEqual(options.suggestions("tri").rows, [.init(name: "tri"), .init(name: "trip")])
    }

    func testPickerOnlyOffersParentsThatCanStandOnTheirOwn() async {
        let options = await NoteTagOptions.load(source: .buffer, text: "#2026/winter #travel/north", including: nil)
        XCTAssertEqual(options.suggestions("").rows, [.init(name: "travel")])
        XCTAssertTrue(options.suggestions("2026").rows.isEmpty)
    }

    func testReturnAddsTheTagHighlightedWithTheArrowKey() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let folder = root.appendingPathComponent("Field Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "#travel/iceland/winter".write(to: folder.appendingPathComponent("Aurora.md"), atomically: true, encoding: .utf8)
        let library = try XCTUnwrap(store.addLibrary(url: folder))
        let id = DocumentID(libraryID: library.id, relativePath: "Aurora.md")
        let reader = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 490), styleMask: .borderless, backing: .buffered, defer: true)
        reader.contentView = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
            .environment(AppSceneCoordinator()))
        defer { reader.contentView = nil }
        store.openDocument(id)
        try await wait {
            reader.contentView?.layoutSubtreeIfNeeded()
            return store.sourceEditor.readingPosition.view != nil && store.canTag(id)
        }
        let request = try XCTUnwrap(NoteTagRequest(id, in: store, query: "tr"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var added = false
        let host = NSHostingView(rootView: NoteTagPicker(store: store, request: request) { added = true }.defaultAppStorage(defaults))
        let window = BrowserHostWindow(contentRect: NSRect(x: 0, y: 0, width: 318, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        defer { window.close() }
        window.contentView = host
        window.orderFront(nil)
        publishAccessibility()
        func press(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            try window.sendEvent(XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
            )))
        }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return (window.firstResponder as? NSTextView)?.string == "tr"
        }
        // The arrow can arrive before SwiftUI redraws for the new query.
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        field.insertText("a", replacementRange: NSRange(location: 2, length: 0))
        XCTAssertEqual(field.string, "tra")
        try press("\u{f701}", 125, [.function, .numericPad])
        try await wait { accessibilityStaticText(under: host).contains { $0.hasPrefix("Adds #travel/iceland ") } }
        XCTAssertFalse(defaults.bool(forKey: NoteTagRequest.learnedKey))
        try press("\r", 36)
        try await wait { added }
        XCTAssertEqual(store.sourceEditor.text, "#travel/iceland/winter #travel/iceland")
        XCTAssertTrue(defaults.bool(forKey: NoteTagRequest.learnedKey))
    }

    func testTagBrowserCopyAndFooterStates() {
        XCTAssertEqual(
            TagBrowser.emptyLibraryDescription,
            "Type #travel in a note. Your tag will appear here."
        )
        let tree = TagTree(["travel": [], "travel/north": [], "trip": [], "trip/a": [], "trip/b": [],
                            "deep": [], "deep/er": [], "deep/er/still": [], "leaf": []])
        func note(_ tag: String?, failed: Bool = false, loaded: Bool = true) -> String? {
            TagBrowser.countFooterNote(failed: failed, loaded: loaded, selected: tag, tree: tree)
        }
        XCTAssertNil(note(nil))
        XCTAssertNil(note("travel", failed: true))
        XCTAssertNil(note("travel", loaded: false))
        XCTAssertNil(note("leaf"))
        XCTAssertNil(note("travel/north"))
        XCTAssertEqual(note("travel"), "Includes #travel/north. Each note counts once.")
        XCTAssertEqual(note("trip"), "Includes nested tags. Each note counts once.")
        XCTAssertEqual(note("deep"), "Includes nested tags. Each note counts once.")
        XCTAssertEqual(TagBrowser.noteCountLabel(1), "1 note")
        XCTAssertEqual(TagBrowser.noteCountLabel(7), "7 notes")
        XCTAssertEqual(IndexingProgressView.title(for: "Harbor"), "Updating search in Harbor…")
    }

    private func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<500 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw BrowserFailure.timeout
    }

    private enum BrowserFailure: Error { case timeout }
}

/// Handle keys as the key window would, without activating the app.
private final class BrowserHostWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}
