import NeonInkCore
import SwiftUI

struct ObsidianVaultImportView: View {
    let store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var hints: [URL] = []
    @State private var selection: URL?
    @State private var preview: VaultPreview?
    @State private var confirming = false
    @State private var changed = false
    @State private var request = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.plus")
                    .font(.largeTitle).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Import Obsidian Vaults").font(.title2.bold())
                    Text("Open the original folder in place. Your notes and settings stay where they are.")
                        .foregroundStyle(.secondary)
                }
            }
            GroupBox {
                if let selection {
                    VStack(alignment: .leading, spacing: 12) {
                        location(selection)
                        Divider()
                        if let preview {
                            ScrollView {
                                details(preview).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else {
                            ProgressView("Checking folder…").frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }.padding(10)
                } else if hints.isEmpty {
                    ContentUnavailableView("Choose a vault folder", systemImage: "folder",
                                           description: Text("Use Browse to choose any notes folder, even without Obsidian installed."))
                } else {
                    List(hints, id: \.self) { url in
                        Button {
                            check(url)
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill").foregroundStyle(.tint)
                                location(url)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }.scrollContentBackground(.hidden)
                }
            }.frame(maxHeight: .infinity)
            Label("Import creates no Inbox requests and grants no agent access.", systemImage: "lock")
                .foregroundStyle(.secondary)
            HStack {
                Button("Browse…", action: browse).disabled(confirming)
                if let selection {
                    if !hints.isEmpty { Button("Back") { check(nil) } }
                    Button("Check Again") { check(selection) }
                }
                Spacer()
                Button("Cancel") {
                    confirming = false
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                if selection != nil {
                    Button(openTitle) {
                        confirming = true
                        request = UUID()
                    }.keyboardShortcut(.defaultAction).disabled(preview?.destination == nil || confirming)
                }
            }
        }
        .padding(22)
        .frame(width: 590, height: 430)
        .task { hints = await ObsidianRegistry.suggestions() }
        .task(id: request) { [request] in
            guard let selection else { return }
            let current = await VaultPreview.inspect(selection, libraries: store.libraries)
            guard !Task.isCancelled, request == self.request else { return }
            if confirming {
                confirming = false
                if let preview, current.confirms(preview), current.open(in: store) {
                    dismiss()
                    return
                }
                changed = true
            }
            preview = current
        }
    }

    private var openTitle: String {
        if confirming { return "Checking…" }
        if case .existing = preview?.destination { return "Open Existing Library" }
        return "Add Library"
    }

    private func location(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(url.lastPathComponent).font(.headline).lineLimit(1)
            Text(url.path).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
        }.help(url.path)
    }

    private func details(_ result: VaultPreview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if changed { Text("The folder or library changed. Check the preview before opening.") }
            if case .existing(let overlap) = result.destination {
                Text("Already covered by “\(overlap.existingLibrary.displayName)”").bold()
                Text(overlap.existingLibrary.rootPath).foregroundStyle(.secondary)
                switch overlap {
                case .insideExisting(let library, let path):
                    Text(LibraryFileSystem.isPathExcluded(relativePath: path, exclusions: library.exclusions)
                        ? "This folder is excluded from that library." : "This folder is inside that library.")
                case .enclosesExisting: Text("This folder contains that library. Choose a separate folder to avoid duplicates.")
                case .exactDuplicate: Text("Opening this library keeps its current exclusions and sharing settings.")
                }
            }
            if let problem = result.problem {
                Text(problem)
            } else if showsCounts(result) {
                Label("Available here · \(result.markdown) Markdown · \(result.html) HTML", systemImage: "doc.text")
                Text("Hidden files and folders are skipped.").foregroundStyle(.secondary)
                paths("Excluded folders", result.excluded)
                if !result.unavailable.isEmpty {
                    Text("Download these items in Finder or check their permissions, then choose Check Again.")
                    paths("Unavailable documents or folders", result.unavailable)
                }
                paths("Unavailable attachments and other files · optional", result.attachments)
            }
        }
    }

    private func showsCounts(_ result: VaultPreview) -> Bool {
        if case .existing(let overlap) = result.destination {
            if case .exactDuplicate = overlap { return true }
            return false
        }
        return true
    }

    @ViewBuilder private func paths(_ title: String, _ paths: [String]) -> some View {
        if !paths.isEmpty {
            DisclosureGroup("\(title) (\(paths.count))") {
                LazyVStack(alignment: .leading) {
                    ForEach(paths, id: \.self) { Text($0).textSelection(.enabled) }
                }.foregroundStyle(.secondary)
            }
        }
    }

    private func check(_ url: URL?) {
        selection = url
        confirming = false
        changed = false
        preview = nil
        request = UUID()
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.prompt = "Preview"
        if panel.runModal() == .OK, let url = panel.url { check(url) }
    }
}
