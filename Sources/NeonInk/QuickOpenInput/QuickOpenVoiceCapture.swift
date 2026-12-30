import Accessibility
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI

struct QuickOpenVoiceCapture: View {
    let store: AppStore
    let commandName: String?
    let cancel: () -> Void
    let captured: (String) -> Void
    @State private var recording = QuickOpenRecording()
    @State private var setup = false

    var body: some View {
        let colors = store.activeColors
        let voice = store.sourceEditor.dictation
        VStack(alignment: .leading, spacing: 12) {
            let title = recording.phase == .idle ? commandName ?? recording.phase.title : recording.phase.title
            Label(title, systemImage: recording.phase == .listening ? "mic.fill" : "mic")
                .font(.headline).lineLimit(2).accessibilityAddTraits(.isHeader)
            if recording.phase == .idle {
                Text("Audio stays on this Mac. Review the transcript before you use it.")
                    .fixedSize(horizontal: false, vertical: true)
                Button { setup = true } label: {
                    Label(voice.models.provider.rawValue, systemImage: "gearshape")
                }
                .accessibilityLabel("Dictation settings, \(voice.models.provider.rawValue)")
                .popover(isPresented: $setup) {
                    DictationSettings(writeFirst: store.suggestionService.voiceEnabled, voice: voice, models: voice.models)
                }
                if let failure = recording.failure {
                    Text(failure).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                }
            } else if recording.phase == .listening {
                ProgressView(value: recording.level)
                    .accessibilityLabel("Microphone level")
                Text("Press Return to stop or Escape to cancel.").foregroundStyle(colors.mutedText.swiftUIColor)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(recording.phase.title)
            }
            HStack {
                Spacer(minLength: 0)
                Button("Cancel") {
                    recording.cancel()
                    cancel()
                }.keyboardShortcut(.cancelAction)
                if recording.phase == .idle || recording.phase == .listening {
                    Button(recording.phase == .idle ? "Start Recording" : "Stop Recording") {
                        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
                        if recording.phase == .idle {
                            recording.start(store: store, captured: captured)
                        } else {
                            recording.stop()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(setup || voice.active || voice.settings)
                }
            }
        }
        .padding(16)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor)
        .background(RecordingHost(recording: recording))
        .onDisappear { recording.cancel() }
        .onChange(of: recording.phase) { _, phase in
            if phase != .idle { AccessibilityNotification.Announcement(phase.title).post() }
        }
        .onChange(of: recording.failure) { _, failure in
            if let failure { AccessibilityNotification.Announcement(failure).post() }
        }
    }
}

/// Bind to this sheet, never whichever window happens to be key.
private struct RecordingHost: NSViewRepresentable {
    let recording: QuickOpenRecording

    final class Probe: NSView {
        weak var recording: QuickOpenRecording?
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { recording?.cancel() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidHide() {
            super.viewDidHide()
            recording?.cancel()
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.recording = recording
        recording.host = probe
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) {}
}

@MainActor @Observable
final class QuickOpenRecording {
    enum Phase {
        case idle, authorizing, preparing, listening, finishing
        var title: String {
            switch self {
            case .idle: QuickOpenComposition.memo.title
            case .authorizing: "Checking microphone access…"
            case .preparing: "Getting ready to record…"
            case .listening: "Recording on this Mac"
            case .finishing: "Finishing the transcript…"
            }
        }
    }

    weak var host: NSView?
    private(set) var phase = Phase.idle
    private(set) var level = 0.0
    private(set) var failure: String?
    private var run = UUID()
    private var task: Task<Void, Never>?
    private var microphone: (any DictationInput)?
    private var observers: [NSObjectProtocol] = []
    private var started = Date.now
    private var seconds = 0

    private func ready(_ window: NSWindow) -> Bool {
        host?.window === window && host?.isHiddenOrHasHiddenAncestor == false &&
            window.isKeyWindow && window.isVisible && !window.isMiniaturized && window.attachedSheet == nil
    }

    private func observe(_ window: NSWindow) {
        let events = [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                      NSWindow.willMiniaturizeNotification, NSWindow.willBeginSheetNotification,
                      NSWindow.didChangeOcclusionStateNotification]
        observers = events.map { event in
            NotificationCenter.default.addObserver(forName: event, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    if event == NSWindow.didChangeOcclusionStateNotification, window.occlusionState.contains(.visible) { return }
                    // After Stop the microphone is off. Keep transcribing in the background.
                    if self.phase == .finishing,
                       event == NSWindow.didResignKeyNotification || event == NSWindow.didChangeOcclusionStateNotification ||
                       event == NSWindow.willMiniaturizeNotification { return }
                    // macOS can take focus for its microphone permission prompt.
                    if self.phase == .authorizing, event == NSWindow.didResignKeyNotification || event == NSWindow.didChangeOcclusionStateNotification { return }
                    self.interrupt()
                }
            }
        }
    }

    private func interrupt() {
        let started = phase == .listening || phase == .finishing
        cancel()
        failure = started
            ? "Recording stopped and wasn’t kept. Leave this window in front and start again."
            : "Recording didn’t start. Keep this window in front and try again."
    }

    func cancel() {
        run = UUID()
        task?.cancel()
        task = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        microphone?.stop()
        microphone = nil
        phase = .idle
        level = 0
        failure = nil
    }

    func stop() {
        guard phase == .listening else { return }
        phase = .finishing
        seconds = max(0, Int(Date.now.timeIntervalSince(started).rounded()))
        microphone?.stop()
        microphone = nil
    }

    func start(store: AppStore, input: any DictationInput = DictationMicrophone(),
               provider: (any TranscriptionProvider)? = nil, captured: @escaping (String) -> Void) {
        let voice = store.sourceEditor.dictation
        guard phase == .idle, !voice.active, !voice.settings, let window = host?.window, ready(window) else { return }
        let id = UUID()
        run = id
        failure = nil
        phase = .authorizing
        observe(window)
        task = Task { [self, window] in
            do {
                try Task.checkCancellation()
                try await input.authorize()
                for _ in 0..<20 {
                    if window.isKeyWindow || !window.isVisible || window.attachedSheet != nil { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
                try Task.checkCancellation()
                guard ready(window) else { interrupt(); return }
                phase = .preparing
                let speech = provider ?? voice.models.makeProvider()
                let format = try await speech.prepare()
                try Task.checkCancellation()
                guard ready(window), !voice.active, !voice.settings else { interrupt(); return }
                microphone = input
                let frames = try input.start(format: format, failed: { [weak self] error in
                    guard let self, run == id, phase == .listening else { return }
                    cancel()
                    failure = error.localizedDescription
                }) { [weak self, weak window] value in
                    guard let self, run == id, phase == .listening else { return }
                    guard let window, ready(window) else { interrupt(); return }
                    level = value
                }
                started = .now
                phase = .listening
                let transcript = try await speech.transcribe(frames) { _ in }
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                try Task.checkCancellation()
                guard run == id else { return }
                guard phase == .finishing, host?.window === window else { interrupt(); return }
                guard !transcript.isEmpty else { throw DictationFailure.empty }
                store.usage.record([.recordings: 1, .seconds: seconds, .spokenWords: transcript.usageWords])
                task = nil
                cancel()
                captured(transcript)
            } catch {
                guard run == id else { return }
                cancel()
                failure = (error as? DictationFailure)?.localizedDescription ?? "Check your microphone and dictation settings, then try again."
            }
        }
    }
}
