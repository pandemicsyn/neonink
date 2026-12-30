import AVFoundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class QuickOpenInputTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private final class Panel: NSPanel {
        var focused = true
        override var isVisible: Bool { true }
        override var isKeyWindow: Bool { focused }
    }

    private func panel() -> Panel {
        Panel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 550), styleMask: .titled, backing: .buffered, defer: false)
    }

    private final class Input: DictationInput {
        let pair = SpeechFrames.makeStream()
        var failed: (@MainActor @Sendable (DictationFailure) -> Void)?
        var level: (@MainActor @Sendable (Double) -> Void)?
        var authorized = false
        var stopped = false
        func authorize() async throws { authorized = true }
        func start(format: AVAudioFormat, failed: @escaping @MainActor @Sendable (DictationFailure) -> Void,
                   level: @escaping @MainActor @Sendable (Double) -> Void) throws -> SpeechFrames {
            self.failed = failed
            self.level = level
            return pair.stream
        }

        func stop() {
            stopped = true
            pair.continuation.finish()
        }
    }

    private struct Speech: TranscriptionProvider {
        var words = " Fresh words. "
        func prepare() async throws -> AVAudioFormat {
            try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        }

        func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String {
            preview("partial")
            for try await _ in frames {}
            return words
        }
    }

    func testVoiceOnlyDeliversExplicitStopAndCountsSuccessfulSpeech() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = try makeStore(appSupportDir: workspace).store
        store.usage.setEnabled(true)
        let panel = panel()
        let recording = QuickOpenRecording()
        recording.host = panel.contentView
        let input = Input()
        var results: [String] = []
        panel.focused = false
        recording.start(store: store, input: input, provider: Speech()) { results.append($0) }
        XCTAssertFalse(input.authorized)
        panel.focused = true
        recording.start(store: store, input: input, provider: Speech()) { results.append($0) }
        _ = await waitUntil { recording.phase == .listening }
        input.level?(0.6)
        XCTAssertEqual(recording.level, 0.6)
        XCTAssertTrue(results.isEmpty)
        recording.stop()
        _ = await waitUntil { recording.phase == .idle }
        XCTAssertTrue(input.stopped)
        XCTAssertEqual(results, ["Fresh words."])
        let empty = Input()
        recording.start(store: store, input: empty, provider: Speech(words: " ")) { results.append($0) }
        _ = await waitUntil { recording.phase == .listening }
        recording.stop()
        _ = await waitUntil { recording.phase == .idle }
        XCTAssertEqual(recording.failure, DictationFailure.empty.localizedDescription)
        XCTAssertEqual(results, ["Fresh words."])
        await store.usage.finish()
        let rows = await store.usage.rows(from: .now.addingTimeInterval(-3600))
        XCTAssertEqual(rows.first { $0.metric == .recordings }?.value, 1)
        XCTAssertEqual(rows.first { $0.metric == .spokenWords }?.value, 2)
    }

    func testStoppedMemoFinishesInBackgroundUnlessDismissed() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = try makeStore(appSupportDir: workspace).store
        let panel = panel()
        let recording = QuickOpenRecording()
        recording.host = panel.contentView
        var results: [String] = []

        let discarded = Input()
        recording.start(store: store, input: discarded, provider: Speech(words: "Discarded")) { results.append($0) }
        _ = await waitUntil { recording.phase == .listening }
        recording.stop()
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: panel)
        XCTAssertEqual(recording.phase, .idle)

        let input = Input()
        recording.start(store: store, input: input, provider: Speech()) { results.append($0) }
        _ = await waitUntil { recording.phase == .listening }
        recording.stop()
        XCTAssertTrue(input.stopped)
        panel.focused = false
        for event in [NSWindow.didResignKeyNotification, NSWindow.willMiniaturizeNotification,
                      NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.post(name: event, object: panel)
            XCTAssertEqual(recording.phase, .finishing)
        }
        _ = await waitUntil { recording.phase == .idle }
        XCTAssertNil(recording.failure)
        XCTAssertEqual(results, ["Fresh words."])
        await store.usage.finish()
    }

    func testVoiceDiscardsInterruptedAndSupersededRuns() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = try makeStore(appSupportDir: workspace).store
        let panel = panel()
        let recording = QuickOpenRecording()
        recording.host = panel.contentView
        var previous: Input?
        for event in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                      NSWindow.willMiniaturizeNotification, NSWindow.willBeginSheetNotification, nil] {
            let input = Input()
            recording.start(store: store, input: input, provider: Speech()) { _ in XCTFail("Unexpected transcript") }
            _ = await waitUntil { recording.phase == .listening }
            previous?.failed?(.input)
            XCTAssertEqual(recording.phase, .listening)
            if let event {
                NotificationCenter.default.post(name: event, object: panel)
            } else {
                input.failed?(.input)
            }
            XCTAssertTrue(input.stopped)
            XCTAssertEqual(recording.phase, .idle)
            XCTAssertNotNil(recording.failure)
            previous = input
        }
        let input = Input()
        recording.start(store: store, input: input, provider: Speech()) { _ in XCTFail("Unexpected transcript") }
        _ = await waitUntil { recording.phase == .listening }
        recording.stop()
        recording.cancel()
        await Task.yield()
        XCTAssertNil(recording.failure)
        XCTAssertEqual(recording.phase, .idle)
    }

    func testSelectionTracksSourceWithoutEditorFocus() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let sublist = "    - Lens\n        - Cap\n    - Camera\n  - Bag\n    - Strap\n  - Map"
        let source = "Before **snow 🌨️** after\n\n- Trip\n" + sublist
        _ = try writeUTF8(source, to: "Sky.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
        XCTAssertThrowsError(try QuickOpenTextInput.capture(.selection, in: store))
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = panel()
        panel.contentView = host
        defer { panel.contentView = nil }
        let id = DocumentID(libraryID: library.id, relativePath: "Sky.md")
        store.openDocument(id)
        await flushDocumentWork(store)
        let editor = store.sourceEditor
        _ = await waitUntil { host.layoutSubtreeIfNeeded(); return sourceView(host)?.livePreview != nil }
        let view = try XCTUnwrap(sourceView(host))
        let range = (source as NSString).range(of: "**snow 🌨️**")
        view.setSelectedRange(range)
        panel.focused = false
        let live = try QuickOpenTextInput.capture(.selection, in: store)
        XCTAssertEqual(live.text, "**snow 🌨️**")
        XCTAssertEqual(live.checklistText, live.text)
        XCTAssertEqual(live.documentID, id)
        XCTAssertFalse(try XCTUnwrap(live.sourceLink).contains(root.path))
        editor.selectMode(.source)
        _ = await waitUntil { host.layoutSubtreeIfNeeded(); return view.livePreview == nil }
        XCTAssertFalse(live.stillCurrent(in: store))
        view.setSelectedRange((source as NSString).range(of: sublist))
        let nested = try QuickOpenTextInput.capture(.selection, in: store)
        let checklist = QuickOpenChecklist.render(nested.checklistText)
        XCTAssertEqual(checklist, "    - [ ] Lens\n        - [ ] Cap\n    - [ ] Camera\n  - [ ] Bag\n    - [ ] Strap\n  - [ ] Map")
        let expected = "- [ ] Lens\n    - [ ] Cap\n- [ ] Camera\n- [ ] Bag\n  - [ ] Strap\n- [ ] Map"
        XCTAssertEqual(QuickOpenChecklist.standalone(checklist), expected)
        XCTAssertEqual(QuickOpenChecklist.standalone("\t- [x] Cap\n- [ ] Camera"), "- [x] Cap\n- [ ] Camera")
        for start in ["Lens", "  - Lens", " Lens", " Bag"] {
            let offset = (source as NSString).range(of: start).location
            let partial = NSRange(location: offset, length: source.utf16.count - offset)
            view.setSelectedRange(partial)
            let input = try QuickOpenTextInput.capture(.selection, in: store)
            XCTAssertEqual(input.text, (source as NSString).substring(with: partial))
            let tasks = QuickOpenChecklist.standalone(QuickOpenChecklist.render(input.checklistText))
            XCTAssertEqual(tasks, start == " Bag" ? "- [ ] Bag\n  - [ ] Strap\n- [ ] Map" : expected)
        }
        view.setSelectedRange(range)
        let selection = try QuickOpenTextInput.capture(.selection, in: store)
        view.setSelectedRange(NSRange(location: 0, length: 2))
        XCTAssertFalse(selection.stillCurrent(in: store))
        view.setSelectedRange(range)
        let current = try QuickOpenTextInput.capture(.selection, in: store)
        view.insertText("rain", replacementRange: range)
        XCTAssertEqual(editor.text, "Before rain after\n\n- Trip\n" + sublist)
        let note = try QuickOpenTextInput.capture(.note, in: store)
        XCTAssertEqual(note.text, editor.text)
        try XCTUnwrap(view.undoManager).undo()
        XCTAssertEqual(editor.text, source)
        XCTAssertFalse(note.stillCurrent(in: store))
        XCTAssertFalse(current.stillCurrent(in: store))
        store.noteDrafts.active = NoteDraft(NoteBuffer(id: UUID(), text: "Private"))
        XCTAssertThrowsError(try QuickOpenTextInput.capture(.note, in: store))
        store.noteDrafts.active = nil
        view.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0), replacementRange: view.selectedRange())
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertThrowsError(try QuickOpenTextInput.capture(.note, in: store))
        view.unmarkText()
        store.offlineLibraryIDs.insert(library.id)
        XCTAssertThrowsError(try QuickOpenTextInput.capture(.note, in: store))
        _ = await editor.flushPendingDraft()
    }

    func testReadSelectionUsesRenderedWords() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let source = """
        An **early** [snow](https://example.org)

        - Pack
          - [ ] Lens
            - [x] Cap
          - Camera
        - Leave

        Unselected

        - [ ] Book ferry

        We leave on Friday.

        - [ ] Collect tickets<br>before noon
        - [ ] Pack the bag\("  ")
          and the map
        - [x] Find keys

        See you soon.

        Apples<br>Oranges
        """
        _ = try writeUTF8(source, to: "Sky.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = panel()
        panel.contentView = host
        defer { panel.contentView = nil }
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Sky.md"))
        await flushDocumentWork(store)
        _ = await waitUntil { host.layoutSubtreeIfNeeded(); return sourceView(host)?.livePreview != nil }
        store.sourceEditor.selectMode(.read)
        let passage = store.passageSelection
        _ = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return passage.isReady && passage.linkView?.string.contains("early snow") == true
        }
        let view = try XCTUnwrap(passage.linkView)
        view.setSelectedRange((view.string as NSString).range(of: "early snow"))
        let input = try QuickOpenTextInput.capture(.selection, in: store)
        XCTAssertEqual(input.text, "early snow")
        XCTAssertEqual(try QuickOpenTextInput.capture(.note, in: store).text, source)
        XCTAssertEqual(input.checklistText, input.text)
        view.setSelectedRange((view.string as NSString).range(of: "snow"))
        XCTAssertFalse(input.stillCurrent(in: store))

        let visible = view.string as NSString
        let end = NSMaxRange(visible.range(of: "Leave"))
        func select(from word: String, through limit: Int) throws -> QuickOpenTextInput {
            let start = visible.range(of: word).location
            view.setSelectedRange(NSRange(location: start, length: limit - start))
            return try QuickOpenTextInput.capture(.selection, in: store)
        }
        let list = try select(from: "Pack", through: end)
        XCTAssertEqual(list.text, "Pack\n☐ Lens\n☑ Cap\n• Camera\n• Leave")
        XCTAssertEqual(list.checklistText, "Pack\n  ☐ Lens\n    ☑ Cap\n  • Camera\n• Leave")
        XCTAssertTrue(list.stillCurrent(in: store))
        let partial = try select(from: "Lens", through: end)
        XCTAssertEqual(partial.checklistText, "Lens\n  ☑ Cap\n• Camera\n• Leave")
        let nested = try select(from: "Cap", through: end)
        XCTAssertEqual(nested.checklistText, "Cap\n• Camera\n• Leave")
        XCTAssertFalse(list.stillCurrent(in: store))
        let branch = try select(from: "Lens", through: NSMaxRange(visible.range(of: "Camera")))
        XCTAssertEqual(branch.checklistText, "Lens\n  ☑ Cap\n• Camera")
        let paragraph = try select(from: "Pack", through: NSMaxRange(visible.range(of: "Unselected")))
        let command = SavedCommand(format: .checklist)
        let tasks = try await command.runLocally(text: paragraph.text, checklistText: paragraph.checklistText,
                                                 mergeContinuations: paragraph.canReplaceSelection)
        XCTAssertTrue(tasks.hasSuffix("- [ ] Leave\n- [ ] Unselected"), tasks)
        let heading = QuickOpenChecklist.render("1. Pack\n2. Leave\nThe ferry", mergeContinuations: paragraph.canReplaceSelection)
        XCTAssertEqual(heading, "- [ ] Pack\n- [ ] Leave\n- [ ] The ferry")
        let read = try select(from: "☐ Book", through: NSMaxRange(visible.range(of: "Friday.")))
        let openTasks = SavedCommand(format: .openTasks)
        let open = try await openTasks.runLocally(text: read.text, checklistText: read.checklistText, mergeContinuations: read.canReplaceSelection)
        XCTAssertEqual(open, "- Book ferry")
        XCTAssertEqual(openTasks.localResult(read.checklistText, mergeContinuations: read.canReplaceSelection), open)
        XCTAssertEqual(command.localResult(read.checklistText, mergeContinuations: read.canReplaceSelection), "- [ ] Book ferry\n- [ ] We leave on Friday.")
        let wrapped = "- [ ] Book ferry\n  before Friday"
        XCTAssertEqual(openTasks.localResult(wrapped), "- Book ferry\n  before Friday")
        XCTAssertEqual(SavedCommand(input: .note, format: .openTasks).localResult(wrapped, mergeContinuations: false), "- Book ferry\n  before Friday")
        let more = try select(from: "☐ Collect", through: NSMaxRange(visible.range(of: "soon.")))
        let unfinished = try await openTasks.runLocally(text: more.text, checklistText: more.checklistText, mergeContinuations: more.canReplaceSelection)
        XCTAssertEqual(unfinished, "- Collect tickets before noon\n- Pack the bag and the map", more.text.debugDescription)
        XCTAssertEqual(command.localResult(more.checklistText, mergeContinuations: more.canReplaceSelection),
                       "- [ ] Collect tickets before noon\n- [ ] Pack the bag and the map\n- [x] Find keys\n- [ ] See you soon.")
        let plain = try select(from: "Apples", through: NSMaxRange(visible.range(of: "Oranges")))
        XCTAssertEqual(command.localResult(plain.checklistText, mergeContinuations: plain.canReplaceSelection), "- [ ] Apples\n- [ ] Oranges")
    }
}
