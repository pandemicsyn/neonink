import NeonInkCore
import NeonInkRendering
import SwiftUI

struct FolderContentsView: View {
    let store: AppStore
    let context: WikiLibrary
    private struct Request: Equatable {
        let context: WikiLibrary
        let scanned: Bool
        let scanning: Bool
        let activation: Int
    }

    @State private var inventory: FolderInventory?
    @State private var loaded: WikiLibrary?
    @State private var activation = 0

    var body: some View {
        let pending = store.unlistedFolderContexts
        if !pending.isEmpty {
            UnlistedFolderNotice(store: store, folders: pending)
        }
        if !pending.contains(context) {
            contents
        }
    }

    private var contents: some View {
        let colors = store.activeColors
        let inventory = loaded == context ? self.inventory : nil
        let names = inventory?.names ?? []
        let scan = store.latestSnapshotsByLibrary[context.library.id]?.capturedAt
        return ScrollView {
            VStack(spacing: 12) {
                Image(systemName: names.isEmpty ? "folder" : "doc.on.doc")
                    .font(.system(size: 28, weight: .light)).foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)
                Text(scan == nil || !store.unlistedFolderContexts.isEmpty ? "Folder contents" : "No notes here").font(.headline).accessibilityAddTraits(.isHeader)
                if scan == nil {
                    Text("Show this folder in Finder to see its files.")
                } else if loaded != context {
                    Text("Checking files…")
                } else if inventory == nil {
                    Text("Can’t list files here. Try Finder.")
                } else if let inventory, let summary = Self.summaryText(for: inventory) {
                    Text(summary)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                if !names.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(names, id: \.self) { name in
                            Button { reveal(name) } label: {
                                HStack {
                                    Image(systemName: "doc")
                                    Text(name).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Image(systemName: "magnifyingglass").foregroundStyle(colors.accent.swiftUIColor)
                                }.padding(7).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help("Show \(name) in Finder")
                            .accessibilityLabel("Show \(name) in Finder")
                        }
                    }
                    .background(colors.selection.swiftUIColor.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                }
                Button("Show in Finder") { reveal(nil) }
                if store.canBeginCreation {
                    Button("New Note") { store.beginCreation(.note, at: store.selectedSidebar) }
                        .buttonStyle(.borderedProminent).disabled(store.creation != nil)
                }
            }
            .foregroundStyle(colors.text.swiftUIColor)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(16)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            activation += 1
        }
        .task(id: Request(context: context, scanned: scan != nil,
                          scanning: store.scanningLibraryIDs.contains(context.library.id), activation: activation)) {
            guard scan != nil else { return }
            await context.observeFolder { result in
                guard !Task.isCancelled else { return }
                self.inventory = result
                loaded = context
            }
        }
    }

    static func summaryText(for inventory: FolderInventory) -> String? {
        summaryText(count: inventory.count)
    }

    static func summaryText(count: Int?) -> String? {
        if let count {
            guard count > 0 else { return nil }
            return count == 1 ? "1 other file here" : "\(count) other files here"
        }
        return "For a full list, check Finder."
    }

    private func reveal(_ name: String?) {
        Task {
            let url = await Task.detached(priority: .userInitiated) { [context] in
                if let name { return context.attachmentURL(named: name) }
                return context.folderURL()
            }.value
            guard let url, store.folderContext == context else {
                store.showBanner("This item is no longer available.", kind: .warning)
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

struct UnlistedFolderNotice: View {
    let store: AppStore
    let folders: [WikiLibrary]

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                Image(systemName: "folder")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(store.activeColors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)
                Text("Contents not listed yet").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(folders, id: \.source) { pending in
                    let scanning = store.scanningLibraryIDs.contains(pending.library.id)
                    let path = pending.source.relativePath
                    let name = path.isEmpty ? pending.library.displayName : path
                    Text("Check “\(name)” in Finder, then refresh when it’s available on this Mac.")
                        .foregroundStyle(store.activeColors.mutedText.swiftUIColor)
                    HStack {
                        Button("Reveal in Finder") { reveal(pending) }
                        Button(scanning ? "Checking…" : "Refresh") { store.scanLibrary(id: pending.library.id) }
                            .disabled(scanning)
                    }
                }
            }
            .foregroundStyle(store.activeColors.text.swiftUIColor)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity).padding(16)
        }
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func reveal(_ pending: WikiLibrary) {
        Task {
            let url = await Task.detached(priority: .userInitiated) { pending.folderURL() }.value
            guard let url, store.unlistedFolderContexts.contains(pending) else {
                store.showBanner("This folder is no longer available.", kind: .warning)
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

extension AppStore {
    var unlistedFolderContexts: [WikiLibrary] {
        guard listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let path = selectedSidebar.folderPath ?? ""
        var result: [WikiLibrary] = []
        for library in libraries where selectedSidebar.libraryID == nil || library.id == selectedSidebar.libraryID {
            guard !offlineLibraryIDs.contains(library.id), let snapshot = latestSnapshotsByLibrary[library.id] else { continue }
            for folder in snapshot.unlistedFolders.sorted() where path.isEmpty || folder == path ||
                LibraryFileSystem.pathSuffix(folder, afterFolderPrefix: path + "/") != nil {
                result.append(WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: folder)))
            }
        }
        return result
    }

    var folderContext: WikiLibrary? {
        guard listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let id = selectedSidebar.libraryID ?? (libraries.count == 1 ? libraries.first?.id : nil),
              !offlineLibraryIDs.contains(id), let library = library(for: id) else { return nil }
        return WikiLibrary(library: library, source: DocumentID(libraryID: id, relativePath: selectedSidebar.folderPath ?? ""))
    }
}
