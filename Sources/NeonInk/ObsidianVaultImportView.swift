import NeonInkCore
import SwiftUI

struct ObsidianVaultImportView: View {
    let store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var locations: [VaultLocation] = []
    @State private var highlighted: URL?
    @State private var selection: URL?
    @State private var preview: VaultPreview?
    @State private var confirming = false
    @State private var checking = false
    @State private var changed = false
    @State private var request = UUID()
    @State private var expanded: Set<Section> = []
    @FocusState private var focus: Control?

    private enum Section { case required, cloudOptional, optional, excluded, paths }
    private enum Control { case list, retry, open }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let selection {
                header(selection)
                GroupBox {
                    ScrollView {
                        if let preview {
                            details(preview).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        } else {
                            ProgressView("Checking folder…").padding(.top, 80)
                        }
                    }.id(selection)
                }
            } else {
                picker
            }
            Label(assurance, systemImage: "lock")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Browse…", action: browse).disabled(confirming)
                Spacer()
                Button("Cancel") {
                    request = UUID()
                    checking = false
                    dismiss()
                }.keyboardShortcut(.cancelAction)
                if selection != nil {
                    Button(openTitle) { inspect(confirm: true) }
                        .keyboardShortcut(.defaultAction).focused($focus, equals: .open)
                        .disabled(preview?.destination == nil || checking)
                } else if !locations.isEmpty {
                    Button("Preview") { choose(highlighted) }
                        .keyboardShortcut(.defaultAction).disabled(highlighted == nil)
                }
            }
        }
        .padding(22)
        .frame(width: 590, height: 430)
        .task {
            locations = await ObsidianRegistry.locations()
            highlighted = locations.first?.id
        }
        .task(id: request) { [request] in
            guard checking, let selection else { return }
            let child = preview?.selectableChild(in: store)
            let current = await VaultPreview.inspect(selection, libraries: store.libraries)
            guard !Task.isCancelled, request == self.request else { return }
            checking = false
            if confirming {
                confirming = false
                if let preview, current.confirms(preview), child == current.selectableChild(in: store), current.open(in: store) {
                    dismiss()
                    return
                }
                changed = true
                AccessibilityNotification.Announcement("The folder or library changed. Review the preview.").post()
            } else if let preview, let announcement = current.retryAnnouncement(after: preview) {
                AccessibilityNotification.Announcement(announcement).post()
                if current.problem == nil, current.unavailable.isEmpty, current.destination != nil {
                    focus = .open
                }
            }
            preview = current
        }
    }

    private var assurance: String {
        VaultPreview.assurance(for: preview)
    }

    @ViewBuilder private var picker: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Open Obsidian Vault").font(.title2.bold())
                Text("We’ll check the folder you choose.").foregroundStyle(.secondary)
            }
            Spacer()
            if let countLabel = ObsidianRegistry.suggestionCountLabel(locations.count) {
                Text(countLabel)
                    .foregroundStyle(.secondary)
            }
        }
        if locations.isEmpty {
            ContentUnavailableView("Choose a vault folder", systemImage: "folder",
                                   description: Text("Use Browse to choose any notes folder, even without Obsidian installed."))
        } else {
            ScrollViewReader { proxy in
                List(locations, selection: $highlighted) { location in
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill").foregroundStyle(.secondary)
                        Text(location.id.lastPathComponent).fontWeight(.medium).truncationMode(.middle)
                        Text(location.context).foregroundStyle(.secondary).truncationMode(.tail)
                        Spacer()
                    }
                    .lineLimit(1).padding(.vertical, 5)
                    .help(location.id.path)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(location.accessibilityLabel)
                    .accessibilityValue(location.id.path)
                }
                .contextMenu(forSelectionType: URL.self) { ids in
                    if let url = ids.first { Button("Preview") { choose(url) } }
                } primaryAction: { ids in
                    if let url = ids.first { choose(url) }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .focused($focus, equals: .list)
                .onAppear {
                    focus = .list
                    if let highlighted { proxy.scrollTo(highlighted) }
                }
                .accessibilityLabel("Folders listed by Obsidian")
            }
        }
    }

    private func header(_ url: URL) -> some View {
        HStack(spacing: 12) {
            Button("Back", systemImage: "chevron.left") { choose(nil) }
                .disabled(confirming)
            VStack(alignment: .leading, spacing: 3) {
                Text(preview?.root?.lastPathComponent ?? url.lastPathComponent).font(.title2.bold()).lineLimit(1)
                if case .existing(.enclosesExisting) = preview?.destination {
                    Text("Contains an existing library").foregroundStyle(.secondary)
                } else if case .existing = preview?.destination {
                    Text("Already covered by a library").foregroundStyle(.secondary)
                } else {
                    let path = preview?.root?.path ?? url.path
                    Text(path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(path).textSelection(.enabled)
                }
            }
            Spacer()
            if checking { ProgressView().controlSize(.small) }
        }
    }

    private var openTitle: String {
        if let child = preview?.selectableChild(in: store), let leaf = child.unicodeScalars.split(separator: "/").last {
            return VaultPreview.openActionTitle(for: String(leaf))
        }
        if case .existing(let overlap) = preview?.destination {
            return VaultPreview.openActionTitle(for: overlap.existingLibrary.displayName)
        }
        return "Add Library"
    }

    private func details(_ result: VaultPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if changed { Text("The folder or library changed. Review the preview before opening.").bold() }
            if let recovery = result.recovery {
                recoveryBox(recovery)
                paths("More files to check", recovery.additionalPaths, .required, minimum: 1)
            }
            if case .existing(let overlap) = result.destination {
                coverage(overlap, result)
            }
            if result.problem == nil, showsCounts(result) {
                if let summary = result.documentSummary {
                    Label(summary, systemImage: "doc.text")
                }
                if let cloudSummary = result.cloudDocumentsSummary {
                    Label(cloudSummary, systemImage: "icloud.and.arrow.down")
                }
                if let first = result.cloudAttachments.first {
                    HStack {
                        Image(systemName: "icloud")
                        Text(first).lineLimit(1).truncationMode(.middle).help(first)
                        Text("In iCloud Drive · Download as needed").foregroundStyle(.secondary).fixedSize()
                    }
                    paths("All iCloud attachments", result.cloudAttachments, .cloudOptional, minimum: 2)
                }
                if let first = result.unreadableAttachments.first {
                    HStack {
                        Image(systemName: "doc")
                        Text(first).lineLimit(1).truncationMode(.middle).help(first)
                        Text("You can open the vault without this file.").foregroundStyle(.secondary).fixedSize()
                    }
                    paths("Files we couldn’t read", result.unreadableAttachments, .optional, minimum: 2)
                }
                paths("Excluded folders", result.excluded, .excluded)
                Text("Hidden files and folders are skipped.").foregroundStyle(.secondary)
            }
        }
    }

    private func recoveryBox(_ recovery: VaultPreview.Recovery) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(recovery.headline, systemImage: "exclamationmark.triangle").font(.headline)
            if let path = recovery.path {
                Text(path).lineLimit(2).truncationMode(.middle).help(path).textSelection(.enabled)
            }
            Text(recovery.guidance).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let url = recovery.revealURL {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }.disabled(checking)
                }
                Button("Check Again") { if !checking { inspect(confirm: false) } }
                    .focused($focus, equals: .retry).keyboardShortcut("r")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10).background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func coverage(_ overlap: LibraryOverlap, _ result: VaultPreview) -> some View {
        let library = overlap.existingLibrary
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(library.displayName, systemImage: "books.vertical").font(.headline)
                if let context = result.libraryContext, let name = result.existingRoot?.lastPathComponent {
                    Text(name == library.displayName ? context : context + " › " + name).foregroundStyle(.secondary)
                }
            }.lineLimit(1).truncationMode(.middle)
            switch overlap {
            case .insideExisting(_, let path):
                Label(path.replacingOccurrences(of: "/", with: " › "), systemImage: "arrow.turn.down.right")
                    .padding(.leading, 16)
                if result.childExcluded {
                    Text("This folder is excluded. You can open the library without including it.")
                } else if result.problem == nil {
                    if store.latestSnapshotsByLibrary[library.id] == nil {
                        Text("The library is still loading. You can open the library now.")
                    } else if result.selectableChild(in: store) == nil {
                        Text("This folder isn’t available in the sidebar. You can open the library instead.")
                    } else {
                        Text("Open this folder directly in the existing library.")
                    }
                }
            case .enclosesExisting:
                Text(result.enclosingExplanation(for: library, fallbackURL: selection))
                    .fixedSize(horizontal: false, vertical: true)
            case .exactDuplicate:
                Text("This folder is already a library.")
            }
            DisclosureGroup("Full paths", isExpanded: binding(.paths)) {
                VStack(alignment: .leading, spacing: 5) {
                    if let root = result.existingRoot { Text("Library: \(root.path)") }
                    if let root = result.root { Text("Selection: \(root.path)") }
                }.textSelection(.enabled)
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

    private func binding(_ section: Section) -> Binding<Bool> {
        Binding(get: { expanded.contains(section) }, set: { value in
            if value { expanded.insert(section) } else { expanded.remove(section) }
        })
    }

    @ViewBuilder private func paths(_ title: String, _ paths: [String], _ section: Section, minimum: Int = 1) -> some View {
        if paths.count >= minimum {
            DisclosureGroup("\(title) (\(paths.count))", isExpanded: binding(section)) {
                LazyVStack(alignment: .leading) {
                    ForEach(paths.indices, id: \.self) { index in Text(paths[index]).textSelection(.enabled) }
                }.foregroundStyle(.secondary)
            }
        }
    }

    private func choose(_ url: URL?) {
        selection = url
        expanded.removeAll()
        preview = nil
        inspect(confirm: false)
    }

    private func inspect(confirm: Bool) {
        if confirm, checking { return }
        checking = selection != nil
        confirming = confirm
        changed = false
        request = UUID()
    }

    private func browse() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.prompt = "Preview"
        if panel.runModal() == .OK, let url = panel.url { choose(url) }
    }
}
