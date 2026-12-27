import NeonInkCore
import SwiftUI

struct CreationActions: View {
    let store: AppStore
    let destination: SidebarSelection
    var body: some View {
        Group {
            Button("New Note", systemImage: "square.and.pencil") { store.beginCreation(.note, at: destination) }
            Button("New Folder", systemImage: "folder.badge.plus") { store.beginCreation(.folder, at: destination) }
        }
        .disabled(store.creation != nil || store.organizingItem || !store.creationLibraries.contains { $0.id == destination.libraryID })
    }
}
