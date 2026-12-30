import SwiftUI

/// This route never constructs a VoiceEdit or captures the open document.
struct AskVoiceStart: View {
    let store: AppStore
    let back: () -> Void
    let choose: (String) -> Void
    @State private var transcript = ""
    @State private var recording = true

    private enum Exit { case back, quit }
    @State private var pendingExit: Exit?

    var body: some View {
        content
            .interactiveDismissDisabled(!recording)
            .presentationPreventsAppTermination(true)
            .onDisappear { store.hasQuickOpenTranscript = false }
            .onChange(of: store.quickOpenQuitRequest) {
                if !recording { pendingExit = .quit }
            }
            .alert("Discard this transcript?", isPresented: Binding(get: { pendingExit != nil }, set: { if !$0 { pendingExit = nil } }),
                   presenting: pendingExit) { exit in
                Button("Keep Working", role: .cancel) {}
                Button(exit == .quit ? "Discard & Quit" : "Discard", role: .destructive) {
                    if exit == .quit {
                        store.quitAfterQuickOpen = true
                        store.isQuickOpenPresented = false
                    } else { back() }
                }
            } message: { _ in
                Text("Copy the transcript or choose passages to keep working on your question.")
            }
    }

    @ViewBuilder private var content: some View {
        if recording {
            QuickOpenVoiceCapture(store: store, commandName: "Ask My Notes by Voice", cancel: back) { text in
                store.hasQuickOpenTranscript = true
                transcript = text
                recording = false
            }
        } else {
            VStack(alignment: .leading, spacing: 14) {
                Text("Check your question").font(.headline)
                TextField("Your transcript", text: $transcript, axis: .vertical)
                    .lineLimit(2...7).textFieldStyle(.roundedBorder)
                Text("Start a new conversation. You’ll choose the passages before sending anything. Your open note won’t be sent automatically.")
                    .fixedSize(horizontal: false, vertical: true)
                if store.askSession != nil { Text("Your previous draft stays available in Ask. Earlier answers will be cleared.").font(.callout) }
                HStack {
                    Button("Back") { pendingExit = .back }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Copy Transcript") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transcript, forType: .string)
                    }
                    Button("Choose Passages") { if !QuickOpenSheet.repeatingKey { choose(transcript) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(16)
        }
    }
}
