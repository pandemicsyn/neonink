import SwiftUI

struct DictationActions: View {
    let voice: EditorDictation
    let writeFirst: Bool
    var shortcuts = false

    var body: some View {
        action(write: writeFirst)
        action(write: !writeFirst)
    }

    @ViewBuilder private func action(write: Bool) -> some View {
        let button = Button(voice.commandTitle(write: write)) { voice.performCommand(write: write) }
            .disabled(!voice.commandEnabled(write: write))
        if shortcuts {
            let key = voice.commandShortcut(write: write, writeFirst: writeFirst)
            button.keyboardShortcut(KeyEquivalent(key.first ?? "d"), modifiers: [.control, .shift])
        } else {
            button
        }
    }
}

struct DictationMenu: View {
    let writeFirst: Bool
    @Bindable var voice: EditorDictation
    let ask: () -> Void

    var body: some View {
        Menu {
            DictationActions(voice: voice, writeFirst: writeFirst)
            Button("Ask My Notes by Voice…", action: ask).disabled(voice.active)
            Button("Dictation Settings…") { voice.settings = true }
                .disabled(voice.active)
        } label: {
            Label(writeFirst ? "Write by Voice" : "Dictation", systemImage: voice.active ? "mic.fill" : "mic")
        }
        .help("\(writeFirst ? "Write by Voice" : "Dictation") (⌃⇧\(voice.shortcut.uppercased()))")
        .popover(isPresented: $voice.settings) {
            DictationSettings(writeFirst: writeFirst, voice: voice, models: voice.models).disabled(voice.active)
        }
    }
}

struct DictationSettings: View {
    let writeFirst: Bool
    @Bindable var voice: EditorDictation
    @Bindable var models: DictationModels
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Dictation").font(.headline)
            Picker(writeFirst ? "Write by Voice shortcut" : "Shortcut", selection: $voice.shortcut) {
                ForEach(["d", "m", "v"], id: \.self) { key in Text("⌃⇧" + key.uppercased()).tag(key) }
            }
            if writeFirst { Text("Press ⌃⇧E for local dictation.").foregroundStyle(.secondary) }
            Toggle("Hold shortcut to talk", isOn: $voice.hold)
            Text(voice.hold ? "Release to finish. Escape cancels." : "Press again to finish. Escape cancels.")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Picker("Transcription", selection: $models.provider) {
                Text("Apple Speech").tag(DictationModels.Provider.apple)
                if models.installed { Text("Parakeet Unified English").tag(DictationModels.Provider.parakeet) }
            }
            Text("Audio stays on this Mac. Apple Speech uses your Mac’s language and may download language files.")
                .font(.callout).foregroundStyle(.secondary)
            if let progress = models.progress {
                HStack {
                    if progress == 1 {
                        ProgressView().controlSize(.small)
                        Text("Preparing Parakeet…")
                    } else {
                        ProgressView(value: progress).accessibilityLabel("Downloading Parakeet")
                    }
                    Button(models.canceling ? "Canceling…" : "Cancel") { models.cancel() }.disabled(models.canceling)
                }
            } else if models.installed {
                Button("Remove Parakeet…") { confirmRemoval = true }
                    .confirmationDialog("Remove Parakeet and use Apple Speech?", isPresented: $confirmRemoval) {
                        Button("Remove Parakeet", role: .destructive) { models.remove() }
                    }
            } else {
                Text("Parakeet Unified English is an optional speech model from Hugging Face.").font(.callout)
                Button("Download Parakeet (610 MB)") { models.install() }
            }
            if let error = models.error { Text(error).foregroundStyle(.red) }
        }
        .fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 325)
    }
}

struct DictationOverlay: View {
    let voice: EditorDictation
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let accent = voice.editing ? Color.purple : self.accent
        let cancel = voice.editing ? "Cancel Voice Edit" : "Cancel Dictation"
        VStack {
            if let writer = voice.writer, voice.phase == .retry {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Write by Voice", systemImage: "waveform").font(.headline).foregroundStyle(accent)
                    ScrollView {
                        Text(voice.fallback).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 90)
                    .fixedSize(horizontal: false, vertical: true)
                    if let failure = voice.failure { Text(failure).fontWeight(.medium) }
                    if writer.agentSubmitted() { Text("Check other notes for changes before trying again.") }
                    Text(writer.recipient)
                        .font(.callout).foregroundStyle(.primary.opacity(0.84)).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { voice.cancel() }.keyboardShortcut(.cancelAction)
                        if writer.agentSubmitted() {
                            Button("Copy Transcript") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(voice.fallback, forType: .string)
                            }
                        } else {
                            Button("Retry") { voice.send() }
                                .disabled(!voice.available)
                                .buttonStyle(.borderedProminent).tint(accent)
                        }
                    }
                }
                .padding(14).frame(maxWidth: 380)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.4)))
                .shadow(color: accent.opacity(0.14), radius: 9).padding(.horizontal, 12)
            } else if voice.active {
                if !voice.fallback.isEmpty {
                    Text(voice.fallback).lineLimit(3).truncationMode(.head)
                        .foregroundStyle(voice.editing ? accent : Color.primary)
                        .shadow(color: accent.opacity(0.22), radius: 4)
                        .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                HStack(spacing: 10) {
                    Button(cancel, systemImage: "xmark") { voice.cancel() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("\(cancel) (Esc)")
                    if voice.phase == .listening {
                        Image(systemName: "mic.fill").foregroundStyle(accent).accessibilityLabel("Listening")
                        ViewThatFits {
                            HStack(spacing: 2) {
                                ForEach(voice.levels.indices, id: \.self) { index in
                                    Capsule().frame(width: 2, height: reduceMotion ? 9 : 3 + 19 * voice.levels[index])
                                }
                            }
                            .foregroundStyle(accent).frame(height: 24)
                            .animation(reduceMotion ? nil : .linear(duration: 0.09), value: voice.levels)
                            .accessibilityHidden(true)
                            Color.clear.frame(width: 0, height: 24)
                        }
                        Text(voice.started, style: .timer).monospacedDigit().fixedSize().font(.caption)
                        Button(voice.editing ? "Apply" : "Insert") { voice.toggle() }.buttonStyle(.borderedProminent).tint(accent)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(voice.phase == .preparing ? "Preparing…" : voice.phase == .editing ? "Editing…" : voice.editing ? "Transcribing…" : "Inserting…")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().stroke(accent.opacity(0.4)))
                .shadow(color: accent.opacity(0.14), radius: 9)
            }
        }
        .padding(.bottom, 24)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: voice.active)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if voice.phase == .listening { voice.editorHidden() }
        }
    }
}
