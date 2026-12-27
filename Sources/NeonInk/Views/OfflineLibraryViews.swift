import NeonInkCore
import NeonInkRendering
import SwiftUI

/// The same two actions wherever Neon Ink explains an offline library.
struct OfflineLibraryActions: View {
    let libraries: OfflineLibraries
    var isRefreshing = false
    var controlSize = ControlSize.regular
    let refresh: ([UUID]) -> Void
    let reconnect: (UUID) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { buttons }
            VStack(alignment: .leading, spacing: 6) { buttons }
        }
        .controlSize(controlSize)
    }

    @ViewBuilder private var buttons: some View {
        // Keep the button enabled while it works so keyboard focus stays here.
        Button { refresh(libraries.items.map(\.id)) } label: {
            Text("Refresh").opacity(isRefreshing ? 0 : 1)
                .overlay { if isRefreshing { ProgressView().controlSize(.mini) } }
        }
        .fixedSize()
        .help("Look for the folder in the same place." + (libraries.accessWarning == nil ? "" : " Agent access stays the same."))
        .accessibilityLabel(libraries.single.map { "Refresh \($0.name)" } ?? "Refresh offline libraries")
        .accessibilityValue(isRefreshing ? "Checking" : "")
        if let library = libraries.single {
            Button("Reconnect Folder…") { reconnect(library.id) }
                .fixedSize()
                .help(libraries.accessWarning ?? "Choose the folder in its current location.")
                .accessibilityLabel("Reconnect \(library.name)")
                .accessibilityHint(libraries.accessWarning ?? "Choose the folder in its current location.")
        } else {
            Menu("Reconnect Folder…") {
                ForEach(libraries.items) { library in
                    Button(library.name) { reconnect(library.id) }
                }
            }
            .fixedSize()
            .help(libraries.accessWarning ?? "Choose a library to reconnect.")
            .accessibilityHint(libraries.accessWarning ?? "Choose a library to reconnect.")
        }
    }
}

extension OfflineLibraryActions {
    init(store: AppStore, libraries: OfflineLibraries) {
        self.init(
            libraries: libraries, isRefreshing: libraries.items.contains { store.scanningLibraryIDs.contains($0.id) },
            refresh: { store.refreshOfflineLibraries($0) }, reconnect: { store.presentReconnectPanel(for: $0) }
        )
    }
}

/// Fills the middle pane when it has nothing to list until a folder comes back.
struct OfflineLibraryEmptyState: View {
    let store: AppStore
    let libraries: OfflineLibraries
    let message: String

    var body: some View {
        M2EmptyStateView(
            systemImage: "folder.badge.questionmark", title: libraries.title,
            message: message + " " + libraries.guidance, colors: store.activeColors
        ) {
            OfflineLibraryActions(store: store, libraries: libraries)
        }
        .help(libraries.single.flatMap { store.library(for: $0.id)?.rootPath } ?? "")
    }
}

/// Sits above the requests Neon Ink can still reach.
struct OfflineInboxNotice: View {
    let libraries: OfflineLibraries
    let colors: ThemePaletteColors
    let actions: OfflineLibraryActions?

    var body: some View {
        let notice = libraries.exclusion(of: "requests")
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                // A long folder name must not push the buttons or the list away.
                Text(verbatim: notice)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(3).truncationMode(.middle)
                    .help(notice)
                    .accessibilityLabel("Offline library notice: \(notice)")
                if let actions {
                    Text(verbatim: libraries.guidance)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                    actions
                }
            }
            .foregroundStyle(colors.text.swiftUIColor)
            // Keep the text from becoming a tall strip while the split view measures a zero width.
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .contain)
    }
}

/// Holds the selected note’s place in the reader while there is nothing to read.
struct UnloadedNoteView: View {
    let store: AppStore
    let id: DocumentID
    @State private var showsProgress = false

    var body: some View {
        let colors = store.activeColors
        VStack(spacing: 10) {
            switch store.unloadedNote(id) {
            case .offline(let library, let listOffersRecovery):
                icon("doc.text", colors: colors)
                title(id.fileName, colors: colors)
                Text("“\(library.name)” is offline. Reconnect it to open this note.")
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                if !listOffersRecovery, let libraries = OfflineLibraries([library]) {
                    Text(libraries.guidance).foregroundStyle(colors.mutedText.swiftUIColor)
                    OfflineLibraryActions(store: store, libraries: libraries)
                }
                chooseAnother
            case .checking:
                ZStack {
                    if showsProgress { ProgressView("Looking for “\(id.fileName)”…") }
                }
                // Most checks finish before anyone needs to hear about them.
                .task {
                    try? await Task.sleep(for: .milliseconds(400))
                    if !Task.isCancelled { showsProgress = true }
                }
                .onDisappear { showsProgress = false }
            case .missing:
                icon("doc.questionmark", colors: colors)
                title("Can’t open “\(id.fileName)”", colors: colors)
                Text("The file may have been moved, deleted, or become unreadable.")
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                chooseAnother
            }
        }
        .font(.system(size: 12))
        .multilineTextAlignment(.center)
        .frame(maxWidth: 360)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func icon(_ name: String, colors: ThemePaletteColors) -> some View {
        Image(systemName: name)
            .font(.system(size: 30, weight: .light))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .accessibilityHidden(true)
    }

    private func title(_ text: String, colors: ThemePaletteColors) -> some View {
        Text(verbatim: text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(colors.text.swiftUIColor)
            .lineLimit(3).truncationMode(.middle)
            .help(id.relativePath)
            .accessibilityAddTraits(.isHeader)
    }

    /// Quick Open leaves the current collection or library selected until someone opens a note.
    @ViewBuilder private var chooseAnother: some View {
        if store.libraries.contains(where: { !store.offlineLibraryIDs.contains($0.id) }) {
            Button("Choose Another Note…") { store.quickOpen() }
                .buttonStyle(.link)
                .help("Quick Open (⌘K)")
                .accessibilityHint("Opens Quick Open")
        }
    }
}
