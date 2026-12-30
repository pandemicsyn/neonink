import AVFoundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class DictationTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private final class Panel: NSPanel {
        var focused = true
        override var isVisible: Bool { true }
        override var isKeyWindow: Bool { focused }
    }

    private final class Input: DictationInput {
        let pair = SpeechFrames.makeStream()
        var failed: (@MainActor @Sendable (DictationFailure) -> Void)?
        var authorized = false
        var stopped = false
        var permissionReply: (() -> Void)?
        func authorize() async throws {
            authorized = true
            permissionReply?()
        }

        func start(format: AVAudioFormat, failed: @escaping @MainActor @Sendable (DictationFailure) -> Void, level: @escaping @MainActor @Sendable (Double) -> Void) throws -> SpeechFrames {
            self.failed = failed
            return pair.stream
        }

        func stop() { stopped = true; pair.continuation.finish() }
    }

    private struct ScriptedSpeech: TranscriptionProvider {
        func prepare() async throws -> AVAudioFormat { try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)) }
        func transcribe(_ frames: SpeechFrames, preview: @escaping PartialTranscript) async throws -> String {
            preview("snow")
            for try await _ in frames {}
            return "snow fell."
        }
    }

    func testInterleavedStereoMeasuresBothInputs() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        buffer.frameLength = 256
        let base = try XCTUnwrap(buffer.floatChannelData?[0])
        for i in 0..<256 {
            base[2 * i] = 0
            base[2 * i + 1] = 0.25
        }
        let levels = try XCTUnwrap(DictationMicrophone.levels(buffer))
        XCTAssertEqual(levels.peak, 0.25)
        XCTAssertEqual(levels.rms, 0.25, accuracy: 0.0001)
    }

    func testAudioBudgetCountsSamplesAndReclaimsConsumedBuffers() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048))
        let budget = AudioBudget(samples: 2048)
        var packets: [QueuedAudio] = []
        buffer.frameLength = 256
        for _ in 0..<8 {
            packets.append(try XCTUnwrap(QueuedAudio(AVReadOnlyAudioPCMBuffer(copying: buffer), budget: budget)))
        }
        XCTAssertNil(QueuedAudio(AVReadOnlyAudioPCMBuffer(copying: buffer), budget: budget))
        packets.removeAll()
        buffer.frameLength = 2048
        XCTAssertNotNil(QueuedAudio(AVReadOnlyAudioPCMBuffer(copying: buffer), budget: budget))
    }

    func testSilentFirstChannelDoesNotHideSpeechOnAnotherInput() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        buffer.frameLength = 256
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<256 {
            channels[0][i] = 0
            channels[1][i] = i.isMultiple(of: 2) ? 0.25 : -0.25
        }
        let levels = try XCTUnwrap(DictationMicrophone.levels(buffer))
        XCTAssertEqual(levels.peak, 0.25)
        XCTAssertEqual(levels.rms, 0.25, accuracy: 0.0001)
    }

    func testSpeechOnsetDiscardsSilenceAndKeepsFirstWordAndPauses() {
        var gate = SpeechOnset<Int>()
        var frames: [Int] = []
        for i in 0..<100 {
            gate.accept(i, duration: 0.05, rms: i == 12 ? 0.01 : 0.00001) { frames.append($0) }
        }
        XCTAssertFalse(gate.opened)
        XCTAssertTrue(frames.isEmpty)
        for i in 100...104 {
            gate.accept(i, duration: 0.05, rms: i < 102 ? 0.001 : 0) { frames.append($0) }
        }
        XCTAssertTrue(gate.opened)
        XCTAssertTrue((92...93).contains(frames.first ?? 0))
        XCTAssertEqual(Array(frames.suffix(5)), Array(100...104))
    }

    func testReleaseTailWaitsForQuietButHasAHardLimit() {
        var tail = ReleaseTail()
        let start = ContinuousClock.now
        XCTAssertFalse(tail.finished(since: start, now: start + .milliseconds(199)))
        XCTAssertTrue(tail.finished(since: start, now: start + .milliseconds(200)))
        tail.observe(level: 0.5, now: start + .milliseconds(190))
        XCTAssertFalse(tail.finished(since: start, now: start + .milliseconds(200)))
        XCTAssertTrue(tail.finished(since: start, now: start + .milliseconds(310)))
        tail.observe(level: 0.5, now: start + .milliseconds(590))
        XCTAssertTrue(tail.finished(since: start, now: start + .milliseconds(600)))
    }

    func testRecordingRequiresAnUncoveredKeyEditor() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        _ = try writeUTF8("Light", to: "Sky.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
        let editor = store.sourceEditor
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 550), styleMask: .titled, backing: .buffered, defer: false)
        panel.contentView = host
        defer { panel.contentView = nil }
        let voice = editor.dictation
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Sky.md"))
        await flushDocumentWork(store)
        let attached = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return voice.available && sourceView(host)?.livePreview != nil
        }
        XCTAssertTrue(attached)
        let view = try XCTUnwrap(sourceView(host))
        let blocked = Input()
        panel.focused = false
        voice.begin(input: blocked, provider: ScriptedSpeech())
        XCTAssertFalse(voice.active)
        panel.focused = true
        voice.settings = true
        voice.begin(input: blocked, provider: ScriptedSpeech())
        XCTAssertFalse(voice.active)
        voice.settings = false
        view.researchCovered = true
        voice.begin(input: blocked, provider: ScriptedSpeech())
        XCTAssertFalse(voice.active)
        view.researchCovered = false
        XCTAssertFalse(blocked.authorized)
        for event in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                      NSWindow.willMiniaturizeNotification, NSWindow.willBeginSheetNotification] {
            let input = Input()
            voice.begin(input: input, provider: ScriptedSpeech())
            let recording = await waitUntil { voice.phase == .listening }
            XCTAssertTrue(recording)
            NotificationCenter.default.post(name: event, object: panel)
            XCTAssertTrue(input.stopped)
            XCTAssertFalse(voice.active)
            XCTAssertNil(view.dictationPreview)
            XCTAssertEqual(editor.text, "Light")
        }

        let overloaded = Input()
        voice.begin(input: overloaded, provider: ScriptedSpeech())
        _ = await waitUntil { voice.phase == .listening }
        overloaded.failed?(.overflow)
        XCTAssertTrue(overloaded.stopped)
        XCTAssertFalse(voice.active)
        XCTAssertEqual(editor.text, "Light")

        let released = Input()
        voice.begin(input: released, provider: ScriptedSpeech())
        _ = await waitUntil { voice.phase == .listening }
        voice.releasedShortcut()
        XCTAssertFalse(released.stopped)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        XCTAssertTrue(released.stopped)
        XCTAssertFalse(voice.active)
        XCTAssertEqual(editor.text, "Light")

        let permission = Input()
        permission.permissionReply = {
            panel.focused = false
            Task { @MainActor in
                await Task.yield()
                panel.focused = true
            }
        }
        voice.begin(input: permission, provider: ScriptedSpeech())
        let restored = await waitUntil { voice.phase == .listening }
        XCTAssertTrue(restored)
        voice.cancel()
        let draftInput = Input()
        voice.begin(input: draftInput, provider: ScriptedSpeech())
        let started = await waitUntil { voice.phase == .listening }
        XCTAssertTrue(started)
        store.noteDrafts.active = NoteDraft(NoteBuffer(id: UUID(), text: "Draft"))
        let stopped = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return draftInput.stopped
        }
        XCTAssertTrue(stopped)
        XCTAssertFalse(voice.available)
        XCTAssertFalse(voice.active)
        XCTAssertEqual(editor.text, "Light")
    }

    func testVoiceEditRetainsTranscriptAcrossDiskReload() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let file = try writeUTF8("Light", to: "Sky.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
        let editor = store.sourceEditor
        editor.session.startAutosaving()
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 550), styleMask: .titled, backing: .buffered, defer: false)
        panel.contentView = host
        defer { panel.contentView = nil }
        let voice = editor.dictation
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Sky.md"))
        await flushDocumentWork(store)
        let attached = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return voice.available && sourceView(host)?.livePreview != nil
        }
        XCTAssertTrue(attached)
        let view = try XCTUnwrap(sourceView(host))
        let writer = VoiceWriter(recipient: "Example") { request, _ in
            if !request.prompt.contains("Sunlight") { throw SuggestionError.unavailable }
            return #"{"edits":[{"find":"Sunlight","replace":"Daylight"}]}"#
        }
        voice.begin(input: Input(), provider: ScriptedSpeech(), writer: writer)
        _ = await waitUntil { voice.phase == .listening }
        voice.toggle()
        _ = await waitUntil { voice.phase == .retry }
        try "Sunlight".write(to: file, atomically: true, encoding: .utf8)
        _ = await editor.session.refreshFromDisk()
        let refreshed = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return view.string == "Sunlight" && voice.failure == VoiceEdit.Failure.changed.localizedDescription
        }
        XCTAssertTrue(refreshed)
        let original = try XCTUnwrap(editor.session.documentID)
        let renamed = DocumentID(libraryID: library.id, relativePath: "Day.md")
        try FileManager.default.moveItem(at: file, to: root.appendingPathComponent(renamed.relativePath))
        store.currentDocumentID = renamed
        store.loadedDocument = try DocumentLoader.load(documentID: renamed, in: library)
        let moved = await editor.reconcileExternalRenames([original: renamed], forLibraryID: library.id)
        XCTAssertTrue(moved)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(voice.fallback, "snow fell.")
        voice.send()
        _ = await waitUntil { !voice.active }
        XCTAssertEqual(editor.text, "Daylight")
        _ = await editor.flushPendingDraft()
    }

    func testVoiceEditSendsOnStopAndRetriesWithOneUndo() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let file = try writeUTF8("Light", to: "Sky.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
        let editor = store.sourceEditor
        editor.session.startAutosaving()
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 550), styleMask: .titled, backing: .buffered, defer: false)
        panel.contentView = host
        defer { panel.contentView = nil }
        let voice = editor.dictation
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Sky.md"))
        await flushDocumentWork(store)
        let attached = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return voice.available && sourceView(host)?.livePreview != nil
        }
        XCTAssertTrue(attached)
        let view = try XCTUnwrap(sourceView(host))
        view.setSelectedRange(NSRange(location: 5, length: 0))
        voice.begin(input: Input(), provider: ScriptedSpeech())
        _ = await waitUntil { voice.phase == .listening }
        voice.toggle()
        _ = await waitUntil { !voice.active }
        XCTAssertEqual(editor.text, "Light snow fell.")
        var sends = 0
        let writer = VoiceWriter(recipient: "Example") { request, current in
            sends += 1
            XCTAssertTrue(request.prompt.contains("snow fell."))
            if sends == 1 {
                view.insertText("Soft ", replacementRange: NSRange(location: 0, length: 0))
                XCTAssertFalse(current())
            }
            return #"{"edits":[{"find":"Light","replace":"**Light**"},{"find":"fell.","replace":"fell!"}]}"#
        }
        voice.begin(input: Input(), provider: ScriptedSpeech(), writer: writer)
        _ = await waitUntil { voice.phase == .listening }
        XCTAssertEqual(voice.fallback, "snow")
        XCTAssertEqual(sends, 0)
        XCTAssertEqual(editor.text, "Light snow fell.")
        voice.toggle()
        _ = await waitUntil { voice.phase == .retry }
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(editor.text, "Soft Light snow fell.")
        XCTAssertEqual(voice.fallback, "snow fell.")
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        voice.send()
        _ = await waitUntil { !voice.active }
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(editor.text, "**Light** snow fell!")
        undo.undo()
        XCTAssertEqual(editor.text, "Light snow fell.")
        undo.undo()
        XCTAssertEqual(editor.text, "Light")
        undo.redo()
        undo.redo()
        XCTAssertEqual(editor.text, "**Light** snow fell!")
        let saved = await waitUntil { (try? String(contentsOf: file, encoding: .utf8)) == "**Light** snow fell!" }
        XCTAssertTrue(saved)
        _ = await editor.flushPendingDraft()
    }

    func testLiveAndSourcePreviewCancellationAndUndo() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let file = try writeUTF8("Light", to: "Sky.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
        let editor = store.sourceEditor
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 700, height: 550), styleMask: .titled, backing: .buffered, defer: false)
        panel.contentView = host
        defer { panel.contentView = nil }
        let voice = editor.dictation
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Sky.md"))
        await flushDocumentWork(store)
        let attached = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return voice.available && sourceView(host)?.livePreview != nil
        }
        XCTAssertTrue(attached)
        let view = try XCTUnwrap(sourceView(host))
        view.setSelectedRange(NSRange(location: 5, length: 0))
        voice.begin(input: Input(), provider: ScriptedSpeech())
        let listening = await waitUntil { voice.phase == .listening }
        XCTAssertTrue(listening)
        XCTAssertEqual(view.dictationPreview?.text, " snow")
        XCTAssertEqual(editor.text, "Light")
        voice.cancel()
        XCTAssertNil(view.dictationPreview)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Light")
        editor.selectMode(.source)
        _ = await waitUntil { host.layoutSubtreeIfNeeded(); return view.livePreview == nil }
        view.setSelectedRange(NSRange(location: 5, length: 0))
        voice.begin(input: Input(), provider: ScriptedSpeech())
        let started = await waitUntil { voice.phase == .listening }
        XCTAssertTrue(started)
        view.insertText("Soft ", replacementRange: NSRange(location: 0, length: 0))
        voice.toggle()
        panel.focused = false
        store.noteDrafts.active = NoteDraft(NoteBuffer(id: UUID(), text: "Draft"))
        let done = await waitUntil { !voice.active }
        XCTAssertTrue(done)
        XCTAssertEqual(editor.text, "Soft Light snow fell.")
        XCTAssertEqual(store.noteDrafts.active?.buffer.text, "Draft")
        store.noteDrafts.active = nil
        _ = await waitUntil { host.layoutSubtreeIfNeeded(); return !view.researchCovered }
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(editor.text, "Soft Light")
        undo.redo()
        XCTAssertEqual(editor.text, "Soft Light snow fell.")
        panel.focused = true
        view.setSelectedRange(NSRange(location: 0, length: 4))
        voice.begin(input: Input(), provider: ScriptedSpeech())
        let replacing = await waitUntil { voice.phase == .listening }
        XCTAssertTrue(replacing)
        view.insertText("Bright", replacementRange: NSRange(location: 0, length: 4))
        voice.toggle()
        _ = await waitUntil { !voice.active }
        XCTAssertEqual(editor.text, "Bright Light snow fell.")
        _ = await editor.flushPendingDraft()
    }

    func testWriteByVoiceTakesTheConfiguredShortcutOnlyWhileEnabled() {
        let voice = EditorDictation()
        XCTAssertEqual(voice.commandShortcut(write: false, writeFirst: false), voice.shortcut)
        XCTAssertEqual(voice.commandShortcut(write: true, writeFirst: true), voice.shortcut)
        XCTAssertEqual(voice.commandShortcut(write: false, writeFirst: true), .local)
        XCTAssertNil(voice.commandShortcut(write: true, writeFirst: false))
        XCTAssertEqual(voice.commandTitle(write: true), "Write by Voice…")
        XCTAssertEqual(voice.commandTitle(write: false), "Dictate on This Mac")
    }

    func testShortcutRequiresConfiguredLetterAndExactModifiers() throws {
        func event(_ modifiers: NSEvent.ModifierFlags, _ key: String) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: key, charactersIgnoringModifiers: key,
                                           isARepeat: false, keyCode: 2))
        }
        let voice = EditorDictation()
        let primary = try event(voice.shortcut.modifiers, voice.shortcut.letter.uppercased())
        let local = try event([.shift, .command], "V")
        XCTAssertEqual(voice.recordingKey(primary, write: true, writeFirst: true), primary.keyCode)
        XCTAssertEqual(voice.recordingKey(local, write: false, writeFirst: true), local.keyCode)
        XCTAssertNil(voice.recordingKey(primary, write: false, writeFirst: true))
        XCTAssertNil(voice.recordingKey(local, write: true, writeFirst: false))
        XCTAssertTrue(try VoiceShortcut.microphone.matches(event([.command, .shift], "M")))
        XCTAssertFalse(try VoiceShortcut.microphone.matches(event([.control, .shift], "M")))
        XCTAssertFalse(try VoiceShortcut.local.matches(event([.command], "v")))
        XCTAssertFalse(try VoiceShortcut.local.matches(event([.command, .shift, .option], "V")))
    }

    func testVoiceDefaultsReserveLocalDictationAndKeepExplicitPreferences() {
        XCTAssertEqual(VoiceShortcut.primary(nil), .microphone)
        XCTAssertEqual(VoiceShortcut.primary("local"), .microphone)
        XCTAssertEqual(VoiceShortcut.primary("invalid"), .microphone)
        XCTAssertEqual(VoiceShortcut.choices.map(\.label), ["⇧⌘M", "⌃⇧D", "⌃⇧M", "⌃⇧V"])
        XCTAssertEqual(VoiceShortcut.local.label, "⇧⌘V")
        for key in VoiceShortcut.allCases {
            XCTAssertEqual(key.binding.key, KeyEquivalent(Character(key.letter)))
            XCTAssertEqual(key.binding.modifiers, key == .microphone || key == .local ? [.command, .shift] : [.control, .shift])
            if key != .local { XCTAssertEqual(VoiceShortcut.primary(key.rawValue), key) }
        }
    }

    func testHoldEndsOnceOnFirstReleaseAndToggleAllowsLaterTyping() throws {
        func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, code: UInt16 = 46) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: "m", charactersIgnoringModifiers: "m",
                                           isARepeat: type == .keyDown, keyCode: code))
        }
        for remaining in [NSEvent.ModifierFlags.shift, .command] {
            var press = VoiceShortcutPress(key: 46, hold: true, modifiers: VoiceShortcut.microphone.modifiers)
            XCTAssertEqual(try press.handle(event(.flagsChanged, [.command, .shift, .capsLock], code: 57)), .pass)
            XCTAssertEqual(try press.handle(event(.keyUp, [.command, .shift], code: 14)), .pass)
            XCTAssertEqual(try press.handle(event(.flagsChanged, remaining, code: 56)), .finishAndPass)
            XCTAssertEqual(try press.handle(event(.keyDown, [])), .consume)
            XCTAssertEqual(try press.handle(event(.keyUp, [])), .pass)
        }
        var custom = VoiceShortcutPress(key: 46, hold: true, modifiers: VoiceShortcut.m.modifiers)
        XCTAssertEqual(try custom.handle(event(.flagsChanged, [.control, .shift])), .pass)
        XCTAssertEqual(try custom.handle(event(.flagsChanged, [.shift])), .finishAndPass)
        var held = VoiceShortcutPress(key: 46, hold: true, modifiers: VoiceShortcut.microphone.modifiers)
        XCTAssertEqual(try held.handle(event(.keyUp, [.command, .shift])), .finishAndConsume)
        XCTAssertEqual(try held.handle(event(.flagsChanged, [])), .pass)
        var toggle = VoiceShortcutPress(key: 46, hold: false, modifiers: VoiceShortcut.microphone.modifiers)
        XCTAssertEqual(try toggle.handle(event(.flagsChanged, [])), .pass)
        XCTAssertEqual(try toggle.handle(event(.keyUp, [])), .pass)
        XCTAssertEqual(try toggle.handle(event(.keyDown, [])), .pass)
    }

    func testInterruptedDownloadCleanupKeepsLiveAndUnrelatedFolders() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let active = root.appendingPathComponent(".parakeet-download-\(getpid())")
        let abandoned = root.appendingPathComponent(".parakeet-download-2147483647")
        let unrelated = root.appendingPathComponent("other")
        for folder in [active, abandoned, unrelated] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        XCTAssertFalse(DictationModels(root: root).installed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
    }

    func testReplacementPreservesMarkdownBoundaries() {
        for sample in [
            "This is **very old**.", "Use `git old`, then", "a **_old_** b", "a ~~old~~ b",
            "say \"old\" now", "This is **very old**—then"
        ] {
            let range = (sample as NSString).range(of: "old")
            XCTAssertEqual(EditorDictation.spaced("word", in: sample, range: range), "word", sample)
        }
        XCTAssertEqual(EditorDictation.spaced("word", in: " old ", range: NSRange(location: 0, length: 5)), " word ")
    }

    func testSpacing() {
        XCTAssertEqual(EditorDictation.spaced("word", in: "A day", range: NSRange(location: 1, length: 1)), " word ")
        XCTAssertEqual(EditorDictation.spaced("word", in: "**bold**", range: NSRange(location: 8, length: 0)), " word")
        XCTAssertEqual(EditorDictation.spaced("word", in: "**bold**", range: NSRange(location: 0, length: 0)), "word ")
        XCTAssertEqual(EditorDictation.spaced("word", in: "[link](url)", range: NSRange(location: 0, length: 0)), "word ")
        XCTAssertEqual(EditorDictation.spaced("雪", in: "朝空", range: NSRange(location: 1, length: 0)), "雪")
        XCTAssertEqual(EditorDictation.spaced("snow", in: "A day", range: NSRange(location: 2, length: 0)), "snow ")
        XCTAssertEqual(EditorDictation.spaced("  ", in: "ice", range: NSRange(location: 3, length: 0)), "")
        XCTAssertEqual(EditorDictation.spaced("word", in: "**bold**", range: NSRange(location: 2, length: 4)), "word")
    }
}
