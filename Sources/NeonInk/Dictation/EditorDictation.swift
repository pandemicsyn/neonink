import AppKit
import AVFoundation
import NeonInkCore
import NeonInkKit
import Observation
import SwiftUI

enum VoiceShortcut: String, CaseIterable {
    case microphone, local
    /// The raw letters are explicit shortcut choices saved by earlier releases.
    case d, m, v

    static let choices: [Self] = [.microphone, .d, .m, .v]

    static func primary(_ saved: String?) -> Self {
        guard let saved, let key = Self(rawValue: saved), choices.contains(key) else { return .microphone }
        return key
    }

    var letter: String {
        switch self {
        case .microphone: "m"
        case .local: "v"
        case .d, .m, .v: rawValue
        }
    }

    private var usesCommand: Bool { self == .microphone || self == .local }
    var modifiers: NSEvent.ModifierFlags { usesCommand ? [.shift, .command] : [.control, .shift] }
    var label: String { (usesCommand ? "⇧⌘" : "⌃⇧") + letter.uppercased() }
    var binding: KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(Character(letter)), modifiers: usesCommand ? [.shift, .command] : [.control, .shift])
    }

    func matches(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.modifierFlags.intersection([.control, .shift, .command, .option, .function]) == modifiers
            && event.charactersIgnoringModifiers?.lowercased() == letter
    }
}

/// Track the physical press even if a modifier comes up before the letter.
struct VoiceShortcutPress {
    var key: UInt16?
    var hold: Bool
    let modifiers: NSEvent.ModifierFlags

    enum Action { case pass, consume, finishAndPass, finishAndConsume }

    mutating func handle(_ event: NSEvent) -> Action {
        guard let key else { return .pass }
        if event.type == .flagsChanged, hold, !event.modifierFlags.isSuperset(of: modifiers) {
            hold = false
            return .finishAndPass
        }
        guard event.keyCode == key else { return .pass }
        if event.type == .keyDown, event.isARepeat { return .consume }
        if event.type == .keyUp {
            self.key = nil
            return hold ? .finishAndConsume : .pass
        }
        return .pass
    }
}

@MainActor @Observable
final class EditorDictation {
    enum Phase { case idle, preparing, listening, finishing, retry, editing }
    private(set) var writer: VoiceWriter?
    private(set) var failure: String?
    private var pendingGeneration: UInt64?
    private var sameSession: Bool {
        guard let pendingGeneration, let editor else { return false }
        return editor.session.sessionGeneration == pendingGeneration
    }

    var editing: Bool { writer != nil }

    func commandTitle(write: Bool) -> String { write ? editTitle : title }

    func commandEnabled(write: Bool) -> Bool {
        if active { return editing == write }
        return available && (!write || editor?.store?.readingSample == false)
    }

    func performCommand(write: Bool) {
        guard commandEnabled(write: write) else { return }
        if write { toggleEdit() } else { toggle() }
    }

    func commandShortcut(write: Bool, writeFirst: Bool) -> VoiceShortcut? {
        if write == writeFirst { return shortcut }
        return writeFirst ? .local : nil
    }

    var editTitle: String { editing ? (phase == .listening ? "Stop Recording" : "Cancel Voice Edit") : "Write by Voice…" }

    func toggleEdit() {
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        if active {
            if editing { toggle() }
            return
        }
        guard let editor, let document = editor.session.documentID, let writer = editor.store?.voiceWriter(for: document) else { return }
        begin(input: DictationMicrophone(), writer: writer)
    }

    func send() {
        guard phase == .retry, sameSession, let editor, var selected = writer, !selected.agentSubmitted(),
              let document = editor.session.documentID, editor.store?.currentDocumentID == document,
              let view, let window = view.window, canRecord(in: window) else { return }
        if selected.serviceID != nil {
            guard let latest = editor.store?.voiceWriter(for: document) else { return }
            if latest.serviceID != selected.serviceID || latest.recipient != selected.recipient {
                writer = latest
                failure = "The writing service changed. Retry to use the new service."
                return
            }
            // The same editing session can follow a rename. Recheck the current path.
            selected = latest
            writer = latest
        }
        let range = anchor?.range ?? NSRange(location: view.selectedRange().location, length: 0)
        let revision = editor.session.undoResetRevision
        let id = run
        submit(selected, in: view, range: range) { [weak self, weak editor, weak window] in
            guard let self, let window else { return false }
            return id == run && sameSession && editor?.session.documentID == document && editor?.store?.currentDocumentID == document &&
                view.window === window && view.isEditable && editor?.session.undoResetRevision == revision
        }
    }

    private var recordedSeconds = 0
    private(set) var phase = Phase.idle {
        didSet { if phase == .finishing { recordedSeconds = max(0, Int(Date.now.timeIntervalSince(started).rounded())) } }
    }

    private(set) var levels = Array(repeating: 0.0, count: 19)
    private(set) var started = Date.now
    private(set) var fallback = ""
    let models = DictationModels()
    var settings = false
    var shortcut = VoiceShortcut.primary(UserDefaults.standard.string(forKey: "dictation.shortcut")) {
        didSet { UserDefaults.standard.set(shortcut.rawValue, forKey: "dictation.shortcut") }
    }

    var hold = UserDefaults.standard.bool(forKey: "dictation.hold") {
        didSet { UserDefaults.standard.set(hold, forKey: "dictation.hold") }
    }

    private weak var editor: AppEditorController?
    private weak var view: MarkdownSourceTextView?
    private var theme: ResolvedThemeSnapshot?
    private var task: Task<Void, Never>?
    private var tailTask: Task<Void, Never>?
    private var tail = ReleaseTail()
    private var keyMonitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private var microphone: (any DictationInput)?
    private var anchor: EditorAttachmentController.InsertionAnchor?
    private var preview: EditorSuggestionController?
    private var run = UUID()
    var active: Bool { phase != .idle }
    var available: Bool {
        guard !settings, let editor, let store = editor.store else { return false }
        return view != nil && editor.canInsertAttachment && store.noteDrafts.active == nil && !store.researchCoversReader
    }

    /// Check AppKit focus at invocation and again after asynchronous permission and model setup.
    private func canRecord(in window: NSWindow) -> Bool {
        available && view?.window === window && view?.researchCovered == false &&
            window.isKeyWindow && window.isVisible && !window.isMiniaturized && window.attachedSheet == nil
    }

    private func observeWindow(_ window: NSWindow) {
        let events = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                      NSWindow.willMiniaturizeNotification, NSWindow.willBeginSheetNotification]
        windowObservers = events.map { event in
            NotificationCenter.default.addObserver(forName: event, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    // A system permission prompt can temporarily take focus during setup.
                    if event == NSWindow.didResignKeyNotification, self?.phase == .preparing { return }
                    self?.editorHidden()
                }
            }
        }
    }

    var title: String { active && !editing ? (phase == .listening ? "Stop Dictation" : "Cancel Dictation") : "Dictate on This Mac" }

    func attach(_ view: MarkdownSourceTextView, editor: AppEditorController, theme: ResolvedThemeSnapshot) {
        if self.view !== view {
            if self.view != nil || !sameSession { cancel() }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { models.prewarm() }
        }
        self.view = view
        self.editor = editor
        self.theme = theme
        if sameSession, phase == .retry, keyMonitor == nil, let window = view.window {
            installMonitor(in: view, window: window, key: nil, modifiers: [])
        }
    }

    func detach(_ target: MarkdownSourceTextView?) {
        guard target == nil || target === view else { return }
        if sameSession, editor?.session.hasActiveConflict == true {
            interrupt()
            removeObservers()
            preview?.close()
            preview = nil
            view?.dictationPreview = nil
            view = nil
        } else {
            cancel()
            view = nil
            editor = nil
        }
    }

    func recordingKey(_ event: NSEvent?, write: Bool, writeFirst: Bool) -> UInt16? {
        guard let event, commandShortcut(write: write, writeFirst: writeFirst)?.matches(event) == true else { return nil }
        return event.keyCode
    }

    func toggle() {
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        switch phase {
        case .preparing, .finishing, .retry, .editing: cancel()
        case .listening:
            tailTask?.cancel()
            phase = .finishing
            microphone?.stop()
        case .idle: begin(input: DictationMicrophone())
        }
    }

    /// Only a hold-to-talk release waits for the end of a syllable. Explicit
    /// Stop, Escape and focus loss always cut the microphone immediately.
    func releasedShortcut() {
        if phase == .preparing { cancel(); return }
        guard phase == .listening, tailTask == nil else { return }
        let released = ContinuousClock.now
        tailTask = Task { [weak self] in
            while let self, !Task.isCancelled, phase == .listening {
                if tail.finished(since: released) {
                    phase = .finishing
                    microphone?.stop()
                    return
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    func editorHidden() {
        guard phase == .listening || phase == .preparing else { return }
        cancel()
        editor?.store?.showBanner("Dictation stopped when you left the editor. No text was inserted.", kind: .warning)
    }

    func interrupt() {
        guard active else { return }
        if sameSession, phase == .editing || phase == .retry {
            run = UUID()
            task?.cancel()
            task = nil
            anchor?.stop()
            anchor = nil
            phase = .retry
            failure = VoiceEdit.Failure.changed.localizedDescription
            return
        }
        cancel()
        editor?.store?.showBanner(DictationFailure.interrupted.localizedDescription, kind: .warning)
    }

    func cancel() {
        guard active else { return }
        task?.cancel()
        clear()
    }

    private func clear() {
        run = UUID()
        tailTask?.cancel()
        tailTask = nil
        tail = ReleaseTail()
        removeObservers()
        microphone?.stop()
        microphone = nil
        anchor?.stop()
        anchor = nil
        preview?.close()
        preview = nil
        view?.dictationPreview = nil
        fallback = ""
        writer = nil
        pendingGeneration = nil
        failure = nil
        task = nil
        phase = .idle
    }

    private func removeObservers() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        windowObservers.removeAll()
    }

    private func installMonitor(in view: MarkdownSourceTextView, window: NSWindow, key: UInt16?, modifiers: NSEvent.ModifierFlags) {
        var press = VoiceShortcutPress(key: key, hold: hold, modifiers: modifiers)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown, event.keyCode == 53, event.window === window,
               window.firstResponder === view, !view.hasMarkedText(), view.completion?.panel == nil, window.attachedSheet == nil,
               view.enclosingScrollView?.isFindBarVisible != true {
                self.cancel()
                return nil
            }
            guard self.phase == .preparing || self.phase == .listening else { return event }
            switch press.handle(event) {
            case .pass: return event
            case .consume: return nil
            case .finishAndPass:
                self.releasedShortcut()
                return event
            case .finishAndConsume:
                self.releasedShortcut()
                return nil
            }
        }
    }

    func begin(input: any DictationInput, provider suppliedProvider: (any TranscriptionProvider)? = nil, writer: VoiceWriter? = nil) {
        guard !active, available, let editor, let theme, let view, view.isEditable, let window = view.window, canRecord(in: window),
              let document = editor.session.documentID, let store = editor.store,
              !view.hasMarkedText(), view.selectedRanges.count == 1,
              window.makeFirstResponder(view) else { return }
        let revision = editor.session.undoResetRevision
        let generation = editor.session.sessionGeneration
        let id = UUID()
        self.writer = writer
        run = id
        let anchor = EditorAttachmentController.InsertionAnchor(view, range: view.selectedRange())
        self.anchor = anchor
        view.closeSuggestions()
        let preview = EditorSuggestionController.dictation(in: view, theme: theme)
        self.preview = preview
        view.dictationPreview = preview
        let event = NSApp.currentEvent
        let key = recordingKey(event, write: writer != nil, writeFirst: store.writeByVoiceFirst)
        let heldKey = hold ? key : nil
        installMonitor(in: view, window: window, key: key, modifiers: event?.modifierFlags.intersection([.command, .control, .shift]) ?? [])
        phase = .preparing
        observeWindow(window)
        let valid: @MainActor () -> Bool = { [weak self, weak editor, weak store, weak view, weak window] in
            guard let self, let editor, let store, let view, let window else { return false }
            return run == id && editor.canInsertAttachment && view.window === window && view.isEditable &&
                editor.session.documentID == document && store.currentDocumentID == document &&
                editor.session.sessionGeneration == generation && editor.session.undoResetRevision == revision &&
                (writer != nil || anchor.range != nil)
        }
        task = Task {
            defer { if run == id && phase != .retry && phase != .editing { clear() } }
            do {
                try Task.checkCancellation()
                guard valid(), canRecord(in: window) else { editorHidden(); return }
                try await input.authorize()
                // AppKit can restore the key window just after the permission reply.
                for _ in 0..<20 {
                    if window.isKeyWindow || !window.isVisible || window.attachedSheet != nil { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try Task.checkCancellation()
                guard valid(), canRecord(in: window) else { editorHidden(); return }
                let provider = suppliedProvider ?? models.makeProvider()
                let format = try await provider.prepare()
                try Task.checkCancellation()
                guard valid() else { throw DictationFailure.interrupted }
                guard canRecord(in: window) else {
                    store.showBanner("Return to the note and start dictation again.", kind: .warning)
                    return
                }
                if let heldKey, !CGEventSource.keyState(.combinedSessionState, key: heldKey) { return }
                microphone = input
                let frames = try input.start(format: format, failed: { [weak self = self] failure in
                    guard let self, self.run == id, self.phase == .listening else { return }
                    self.cancel()
                    store.showBanner(failure.localizedDescription, kind: .warning)
                }) { value in
                    guard self.run == id, self.phase == .listening else { return }
                    guard self.canRecord(in: window) else { self.editorHidden(); return }
                    guard valid() else { self.interrupt(); return }
                    self.tail.observe(level: value)
                    self.levels = Array(self.levels.dropFirst()) + [value]
                }
                started = .now
                levels = Array(repeating: 0, count: 19)
                phase = .listening
                let transcript = try await provider.transcribe(frames) { partial in
                    guard valid(), !view.hasMarkedText() else { return }
                    if writer != nil { self.fallback = partial; return }
                    guard let range = anchor.range else { return }
                    let text = Self.spaced(partial, in: view.string, range: range)
                    self.fallback = preview.previewDictation(text, range: range) ? "" : String(text.suffix(140))
                }
                try Task.checkCancellation()
                guard phase == .finishing, valid(), !view.hasMarkedText() else { throw DictationFailure.interrupted }
                if writer != nil {
                    guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DictationFailure.empty }
                    store.usage.record([.recordings: 1, .seconds: recordedSeconds, .spokenWords: transcript.usageWords])
                    microphone = nil
                    fallback = transcript
                    phase = .retry
                    pendingGeneration = generation
                    failure = "The edit wasn’t sent. Return to the note and try again."
                    send()
                    return
                }
                guard let range = anchor.range else { throw DictationFailure.interrupted }
                let text = Self.spaced(transcript, in: view.string, range: range)
                guard !text.isEmpty else { throw DictationFailure.empty }
                preview.close()
                anchor.stop()
                guard view.insertPlainLFText(text, replacing: range, actionName: "Dictate") else { throw DictationFailure.interrupted }
                store.usage.record([.recordings: 1, .seconds: recordedSeconds, .spokenWords: transcript.usageWords])
            } catch {
                if run == id {
                    store.showBanner((error as? DictationFailure)?.localizedDescription ?? "Dictation stopped. Check your microphone and speech model, then try again.", kind: .warning)
                }
            }
        }
    }

    private func submit(_ writer: VoiceWriter, in view: MarkdownSourceTextView, range: NSRange,
                        valid: @escaping @MainActor () -> Bool) {
        let id = run
        let note = view.string
        let transcript = fallback
        let usage = editor?.store?.usage
        let epoch = usage?.epoch
        phase = .editing
        failure = nil
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self, valid(), available, !view.hasMarkedText(), let editor else { return false }
            return note.utf8.elementsEqual(view.string.utf8) && note.utf8.elementsEqual(editor.text.utf8)
        }
        task = Task {
            do {
                let request = try VoiceEdit(note: note, selection: range, transcript: transcript)
                guard current() else { throw VoiceEdit.Failure.changed }
                let reply = try await writer.send(request, current)
                try Task.checkCancellation()
                guard current() else { throw VoiceEdit.Failure.changed }
                if writer.tools, VoiceEdit.completedElsewhere(reply) {
                    clear()
                    return
                }
                let edit = try request.replacement(for: reply)
                guard Self.apply(edit, in: view, current: current) else {
                    throw VoiceEdit.Failure.changed
                }
                if let usage, usage.epoch == epoch { usage.record([.edits: 1]) }
                clear()
            } catch {
                guard run == id else { return }
                failure = !current() ? VoiceEdit.Failure.changed.localizedDescription :
                    (error as? RouterNoteAgent.Failure)?.localizedDescription ?? (error as? AgentConnection.Failure)?.localizedDescription ?? (error as? VoiceEdit.Failure)?.localizedDescription ?? (error as? SuggestionError)?.voiceMessage ?? "Couldn’t edit this note. Check Settings → Writing and try again."
                phase = .retry
            }
        }
    }

    static func apply(_ edit: (range: NSRange, text: String), in view: MarkdownSourceTextView, current: () -> Bool) -> Bool {
        // A single undoable edit can span folded passages between the requested changes.
        view.foldFilter?.reveal(edit.range, editing: true)
        return current() && view.insertPlainLFText(edit.text, replacing: edit.range, actionName: "Write by Voice")
    }

    static func spaced(_ transcript: String, in source: String, range: NSRange) -> String {
        var text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let target = Range(range, in: source) else { return text }
        func usesSpaces(_ character: Character?) -> Bool {
            guard let scalar = character?.unicodeScalars.first else { return true }
            switch scalar.value {
            case 0x0E00...0x0EFF, 0x3000...0x30FF, 0x3400...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF: return false
            default: return true
            }
        }
        let before = source[..<target.lowerBound]
        let after = source[target.upperBound...]
        // A selection already defines both boundaries. Preserve the user's whitespace
        // and leave surrounding Markdown delimiters exactly where they were.
        if !target.isEmpty, !source[target].allSatisfy({ $0 == " " }) {
            let selected = source[target]
            let prefix = selected.prefix(while: \.isWhitespace)
            let suffix = selected.dropFirst(prefix.count).reversed().prefix(while: \.isWhitespace).reversed()
            return String(prefix) + text + String(suffix)
        }

        let markers = "*_~`\"'"
        let openers = "([{“‘"
        func opensFormatting(_ marker: Character) -> Bool {
            if openers.contains(marker) { return true }
            guard markers.contains(marker) else { return false }
            guard let prior = before.reversed().first(where: { !markers.contains($0) }) else { return true }
            return prior.isWhitespace || openers.contains(prior)
        }

        if let left = before.last, !left.isWhitespace, usesSpaces(left), usesSpaces(text.first),
           !opensFormatting(left), text.first?.isPunctuation != true { text = " " + text }
        if let right = after.first, usesSpaces(right), usesSpaces(text.last) {
            var opening = openers.contains(right)
            if markers.contains(right), before.last?.isWhitespace ?? true,
               let next = after.first(where: { !markers.contains($0) }) {
                opening = next.isLetter || next.isNumber || openers.contains(next)
            }
            if right.isLetter || right.isNumber || opening { text += " " }
        }
        return text
    }
}
