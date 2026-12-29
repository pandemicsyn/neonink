import AppKit
import AVFoundation
import NeonInkCore
import Observation

@MainActor @Observable
final class EditorDictation {
    enum Phase { case idle, preparing, listening, finishing }
    private(set) var phase = Phase.idle
    private(set) var levels = Array(repeating: 0.0, count: 19)
    private(set) var started = Date.now
    private(set) var fallback = ""
    let models = DictationModels()
    var settings = false
    var shortcut = UserDefaults.standard.string(forKey: "dictation.shortcut") ?? "d" {
        didSet { UserDefaults.standard.set(shortcut, forKey: "dictation.shortcut") }
    }

    var hold = UserDefaults.standard.bool(forKey: "dictation.hold") {
        didSet { UserDefaults.standard.set(hold, forKey: "dictation.hold") }
    }

    private weak var editor: AppEditorController?
    private weak var view: MarkdownSourceTextView?
    private var theme: ResolvedThemeSnapshot?
    private var task: Task<Void, Never>?
    private var keyMonitor: Any?
    private var microphone: (any DictationInput)?
    private var anchor: EditorAttachmentController.InsertionAnchor?
    private var preview: EditorSuggestionController?
    private var run = UUID()
    var active: Bool { phase != .idle }
    var available: Bool { editor?.canInsertAttachment == true && view != nil }
    var title: String { active ? (phase == .listening ? "Stop Dictation" : "Cancel Dictation") : "Start Dictation" }

    func attach(_ view: MarkdownSourceTextView, editor: AppEditorController, theme: ResolvedThemeSnapshot) {
        if self.view !== view { cancel() }
        self.view = view
        self.editor = editor
        self.theme = theme
    }

    func detach(_ target: MarkdownSourceTextView?) {
        guard target == nil || target === view else { return }
        cancel()
        view = nil
        editor = nil
    }

    static func matches(_ event: NSEvent, shortcut: String) -> Bool {
        event.type == .keyDown && event.modifierFlags.intersection([.control, .shift, .command, .option]) == [.control, .shift]
            && event.charactersIgnoringModifiers?.lowercased() == shortcut
    }

    func toggle() {
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        switch phase {
        case .preparing, .finishing: cancel()
        case .listening:
            phase = .finishing
            microphone?.stop()
        case .idle: begin(input: DictationMicrophone(), provider: models.makeProvider())
        }
    }

    func resignedActive() {
        guard phase == .listening else { return }
        cancel()
        editor?.store?.showBanner("Dictation stopped when you left Neon Ink. No text was inserted.", kind: .warning)
    }

    func interrupt() {
        guard active else { return }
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
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        microphone?.stop()
        microphone = nil
        anchor?.stop()
        anchor = nil
        preview?.close()
        preview = nil
        view?.dictationPreview = nil
        fallback = ""
        task = nil
        phase = .idle
    }

    func begin(input: any DictationInput, provider: any TranscriptionProvider) {
        guard !active, available, let editor, let theme, let view, view.isEditable, let window = view.window,
              let document = editor.session.documentID, let store = editor.store,
              !view.hasMarkedText(), view.selectedRanges.count == 1,
              window.makeFirstResponder(view) else { return }
        let revision = editor.session.undoResetRevision
        let generation = editor.session.sessionGeneration
        let id = UUID()
        run = id
        let anchor = EditorAttachmentController.InsertionAnchor(view, range: view.selectedRange())
        self.anchor = anchor
        view.closeSuggestions()
        let preview = EditorSuggestionController.dictation(in: view, theme: theme)
        self.preview = preview
        view.dictationPreview = preview
        let event = NSApp.currentEvent
        let key = event.flatMap { Self.matches($0, shortcut: shortcut) ? $0.keyCode : nil }
        let heldKey = hold ? key : nil
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown, event.keyCode == 53, event.window === window,
               window.firstResponder === view, !view.hasMarkedText(), view.completion?.panel == nil, window.attachedSheet == nil,
               view.enclosingScrollView?.isFindBarVisible != true {
                self.cancel()
                return nil
            }
            if event.type == .keyDown, event.isARepeat, event.keyCode == key { return nil }
            if event.type == .keyUp, event.keyCode == heldKey {
                if self.phase != .finishing { self.toggle() }
                return nil
            }
            return event
        }
        phase = .preparing
        func valid() -> Bool {
            run == id && available && view.window === window && view.isEditable &&
                editor.session.documentID == document && store.currentDocumentID == document &&
                editor.session.sessionGeneration == generation && editor.session.undoResetRevision == revision &&
                anchor.range != nil
        }
        task = Task {
            defer { if run == id { clear() } }
            do {
                try await input.authorize()
                try Task.checkCancellation()
                let format = try await provider.prepare()
                try Task.checkCancellation()
                guard valid() else { throw DictationFailure.interrupted }
                guard window.isKeyWindow else {
                    store.showBanner("Return to the note and start dictation again.", kind: .warning)
                    return
                }
                if let heldKey, !CGEventSource.keyState(.combinedSessionState, key: heldKey) { return }
                microphone = input
                let frames = try input.start(format: format) { value in
                    guard self.run == id, self.phase == .listening else { return }
                    guard valid() else { self.interrupt(); return }
                    self.levels = Array(self.levels.dropFirst()) + [value]
                }
                started = .now
                levels = Array(repeating: 0, count: 19)
                phase = .listening
                let transcript = try await provider.transcribe(frames) { partial in
                    guard valid(), !view.hasMarkedText(), let range = anchor.range else { return }
                    let text = Self.spaced(partial, in: view.string, range: range)
                    self.fallback = preview.previewDictation(text, range: range) ? "" : String(text.suffix(140))
                }
                try Task.checkCancellation()
                guard phase == .finishing, valid(), !view.hasMarkedText(), let range = anchor.range else { throw DictationFailure.interrupted }
                let text = Self.spaced(transcript, in: view.string, range: range)
                guard !text.isEmpty else { throw DictationFailure.empty }
                preview.close()
                anchor.stop()
                guard view.insertPlainLFText(text, replacing: range, actionName: "Dictate") else { throw DictationFailure.interrupted }
            } catch {
                if run == id {
                    store.showBanner((error as? DictationFailure)?.localizedDescription ?? "Dictation stopped. Check your microphone and speech model, then try again.", kind: .warning)
                }
            }
        }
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
