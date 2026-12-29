import SwiftUI

struct DictationMenu: View {
    @Bindable var voice: EditorDictation

    var body: some View {
        Menu {
            Button(voice.title) { voice.toggle() }
                .disabled(!voice.active && !voice.available)
            Button("Dictation Settings…") { voice.settings = true }
                .disabled(voice.active)
        } label: {
            Label("Dictation", systemImage: voice.active ? "mic.fill" : "mic")
        }
        .help("Dictation (⌃⇧\(voice.shortcut.uppercased()))")
        .popover(isPresented: $voice.settings) {
            DictationSettings(voice: voice, models: voice.models).disabled(voice.active)
        }
    }
}

private struct DictationSettings: View {
    @Bindable var voice: EditorDictation
    @Bindable var models: DictationModels
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Dictation").font(.headline)
            Picker("Shortcut", selection: $voice.shortcut) {
                ForEach(["d", "m", "v"], id: \.self) { key in Text("⌃⇧" + key.uppercased()).tag(key) }
            }
            Toggle("Hold shortcut to talk", isOn: $voice.hold)
            Text(voice.hold ? "Release to insert. Escape cancels." : "Press again to insert. Escape cancels.")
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
        VStack {
            if voice.active {
                if !voice.fallback.isEmpty {
                    Text(voice.fallback).lineLimit(3).truncationMode(.head)
                        .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                HStack(spacing: 10) {
                    Button("Cancel Dictation", systemImage: "xmark") { voice.cancel() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Cancel Dictation (Esc)")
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
                        Button("Insert") { voice.toggle() }.buttonStyle(.borderedProminent).tint(accent)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(voice.phase == .preparing ? "Preparing…" : "Inserting…")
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
