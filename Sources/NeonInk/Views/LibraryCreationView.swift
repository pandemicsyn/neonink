import NeonInkCore
import NeonInkRendering
import SwiftUI

struct CreationActions: View {
    let store: AppStore
    let destination: SidebarSelection
    var body: some View {
        Group {
            Button("New Note", systemImage: "square.and.pencil") { store.beginCreation(.note, at: destination) }
            Button("New Folder", systemImage: "folder.badge.plus") { store.beginCreation(.folder, at: destination) }
        }
        .disabled(store.creation != nil || !store.creationLibraries.contains { $0.id == destination.libraryID })
    }
}

struct LibraryCreationView: View {
    let store: AppStore
    @Bindable var draft: LibraryCreationDraft
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(draft.kind == .note ? "New Note" : "New Folder",
                  systemImage: draft.kind == .note ? "square.and.pencil" : "folder.badge.plus")
                .font(.headline)
            if draft.chooseLibrary {
                Picker("Library", selection: Binding(get: { draft.library.id }, set: { id in
                    if let library = store.library(for: id) { draft.library = library }
                })) {
                    ForEach(store.creationLibraries) { library in
                        Text(store.libraryLabel(for: library.id)).tag(library.id)
                    }
                }
            } else {
                Text([store.libraryLabel(for: draft.library.id), draft.directory].filter { !$0.isEmpty }.joined(separator: " / "))
                    .font(.caption).lineLimit(2).truncationMode(.middle)
            }
            TextField(draft.kind == .note ? "Note name" : "Folder name", text: $draft.name)
                .textFieldStyle(.roundedBorder).focused($focused)
                .onSubmit { submit() }
                .onExitCommand { cancel() }
            if let message = draft.error {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel)
                Button("Create", action: submit).buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .foregroundStyle(store.activeColors.text.swiftUIColor)
        .disabled(draft.submitting)
        .onAppear { focused = true }
    }

    private func cancel() {
        if !draft.submitting { store.creation = nil }
    }

    private func submit() {
        Task {
            focused = false
            await store.submitCreation()
            if store.creation === draft { focused = true }
        }
    }
}
