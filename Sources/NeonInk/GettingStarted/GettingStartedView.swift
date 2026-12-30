import SwiftUI

struct GettingStartedView: View {
    let store: AppStore
    let writingSettings: () -> Void

    var body: some View {
        let personal = !store.personalLibraries.isEmpty
        let canAddSample = personal && store.sampleLibrary == nil
        VStack(alignment: .leading, spacing: 18) {
            Text("Getting Started").font(.title.bold()).accessibilityAddTraits(.isHeader)
            if personal {
                Text("Press ⌘K to find a note, run a command or change a setting.")
                Text(canAddSample
                    ? "Want to explore? Add Field Notes to the sidebar as a separate sample library."
                    : "Select Field Notes in the sidebar to explore the sample library. You can hide it from its menu.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Choose a folder of notes. You can set up writing tools now or later in Settings → Writing.")
            }
            Divider()
            if personal {
                Button("Writing Settings…", systemImage: "text.cursor") {
                    store.showsGettingStarted = false
                    writingSettings()
                }
                .buttonStyle(.link)
                Text("Choose a model for questions, autocomplete or writing by voice. You can use Neon Ink without one.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Close") { store.showsGettingStarted = false }.keyboardShortcut(.cancelAction)
                if canAddSample {
                    Button("Add Field Notes") {
                        store.showsGettingStarted = false
                        store.addFieldNotes()
                    }
                    .disabled(store.welcomeFlow.isPreparingSample)
                    .keyboardShortcut(.defaultAction)
                } else if !personal {
                    Button("Choose a library") {
                        store.showsGettingStarted = false
                        if store.libraries.isEmpty, store.noteDrafts.items.isEmpty {
                            store.selectSidebar(.allLibraries)
                            store.welcomeFlow.chooseAgain()
                        } else {
                            store.presentAddLibraryPanel()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 460)
    }
}

struct FieldNotesRecovery: ViewModifier {
    let store: AppStore

    func body(content: Content) -> some View {
        content.alert("Couldn’t open Field Notes", isPresented: Binding(
            get: { store.welcomeFlow.sampleRecovery != nil },
            set: { if !$0 { store.welcomeFlow.sampleRecovery = nil } }
        ), presenting: store.welcomeFlow.sampleRecovery) { url in
            if let library = store.sampleLibrary {
                Button("Hide Field Notes…") { store.libraryPendingRemoval = library }
            } else {
                Button("Make a Fresh Copy") { store.addFieldNotes(freshCopy: true) }
            }
            if FileManager.default.fileExists(atPath: url.path) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            if store.sampleLibrary != nil {
                Text("Hide the sample, then open Help → Getting Started to try again. Your files will stay in place.")
            } else {
                Text("Neon Ink can make a fresh copy of Field Notes. The original folder and your edits will stay in place.")
            }
        }
    }
}
