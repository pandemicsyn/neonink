import AppKit
import NeonInkKit
import SwiftUI

struct CollectSheet: View {
    let store: AppStore
    @Bindable var draft: CollectDraft
    @FocusState private var editingLink: Bool
    @State private var choosingFolder = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Collect").font(.title2.bold())
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("Save in")
                    Button {
                        choosingFolder = true
                    } label: {
                        HStack {
                            Label(store.notePath(draft.location), systemImage: "folder")
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .accessibilityLabel("Save in")
                    .accessibilityValue(store.notePath(draft.location))
                    .popover(isPresented: $choosingFolder) {
                        CollectFolderPicker(store: store, draft: draft, presented: $choosingFolder)
                    }
                }
                GridRow {
                    Text("Link")
                    TextField("https://example.com/article", text: $draft.link)
                        .accessibilityLabel("Link").focused($editingLink)
                }
                if draft.hasResearch {
                    GridRow {
                        Text("Preview with")
                        Picker("Preview with", selection: Binding(get: { draft.provider }, set: draft.selectProvider)) {
                            Text("On My Mac").tag(CollectDraft.Provider.native)
                            Text("Exa").tag(CollectDraft.Provider.exa).disabled(draft.availability != .available)
                        }.labelsHidden().pickerStyle(.segmented)
                    }
                }
            }
            if draft.source == nil || draft.provider == .exa || draft.previewText.isEmpty {
                Text(disclosure).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let source = draft.source {
                preview(source)
                HStack {
                    Text("Tags")
                    TextField("Separate tags with commas", text: $draft.tags).accessibilityLabel("Tags")
                }
            }
            if let message {
                Label(message, systemImage: "info.circle").font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions
        }
        .padding(22).frame(width: 500)
        .disabled(draft.saving).interactiveDismissDisabled()
        .onAppear { editingLink = draft.link.isEmpty }
        .onChange(of: message) { _, text in
            if let text { AccessibilityNotification.Announcement(text).post() }
        }
        .onChange(of: draft.source) { _, source in
            guard let source, message == nil else { return }
            let status = draft.previewText.isEmpty ? "Bookmark ready" : "Preview ready"
            AccessibilityNotification.Announcement("\(status). \(source.title)").post()
        }
    }

    private var message: String? {
        draft.folderError ?? draft.error ?? draft.notice
    }

    private var disclosure: String {
        guard let host = draft.url?.host() else {
            return draft.link.isEmpty ? "Paste a public web link to preview it or save a bookmark." : "Use a public web link without sign-in details."
        }
        guard draft.location != nil else { return "Choose a folder to see how this link will open." }

        if draft.source != nil && draft.offersPreview {
            return draft.provider == .exa
                ? "Preview sends this link to Exa and uses your Exa credits. Saving the bookmark won’t open it."
                : "Preview opens \(host) directly on your Mac. Saving the bookmark won’t open it."
        }
        if draft.provider == .exa {
            if draft.source != nil { return "Exa found this page on \(draft.source?.url.host() ?? host). To save the text, preview it again on your Mac." }
            return "Preview sends this link to Exa and uses your Exa credits."
        }
        if draft.source != nil { return "Preview from \(draft.source?.url.host() ?? host)" }
        guard draft.hasResearch else { return "Your Mac will open \(host) directly." }
        let reason = switch draft.availability {
        case .budgetReached: "You’ve reached your Exa budget. "
        case .unavailable: draft.nativeOnly ? "This link includes extra details, so it stays out of Exa. " : "Exa is unavailable. "
        case .off: "Exa is off for this library. "
        case .available: ""
        }
        return reason + "Your Mac will open \(host) directly. The link won’t go to Exa."
    }

    private func preview(_ source: ResearchSource) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if draft.provider == .native && !draft.previewText.isEmpty {
                Picker("Save as", selection: $draft.kind) {
                    if draft.article != nil { Text("Article").tag(CollectDraft.Kind.article) }
                    Text("Excerpt").tag(CollectDraft.Kind.excerpt)
                    Text("Bookmark").tag(CollectDraft.Kind.bookmark)
                }.labelsHidden().pickerStyle(.segmented)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text([source.publisher ?? source.url.host(), source.author, source.publishedDate].compactMap { $0 }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                if draft.provider == .exa && !draft.previewText.isEmpty {
                    Text(verbatim: source.title).font(.headline).lineLimit(2)
                }
                if draft.url != source.url {
                    Label("This page redirected. The note will use this address.", systemImage: "arrow.turn.down.right")
                        .font(.callout)
                    ScrollView(.horizontal) {
                        Text(verbatim: source.url.absoluteString).font(.callout).fixedSize().textSelection(.enabled)
                    }.fixedSize(horizontal: false, vertical: true)
                }
                TextField("Note title", text: $draft.title).font(.title3.bold()).accessibilityLabel("Note title")
                Text("Saves as \(draft.filename)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if draft.kind == .excerpt {
                    Text(draft.excerpt.isEmpty ? "Select the passage you want to save." : "Only the selected passage will be saved.")
                        .font(.callout)
                }
                if draft.kind != .bookmark || (draft.provider == .exa && !draft.previewText.isEmpty) {
                    CollectText(text: draft.previewText, draft: draft).frame(height: 145)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var actions: some View {
        HStack {
            if draft.request != nil || draft.saving {
                ProgressView().controlSize(.small)
                Text(draft.saving ? "Saving…" : "Loading preview…").foregroundStyle(.secondary)
            } else if draft.source == nil {
                Button("Keep Link Only") { draft.bookmark() }
                    .disabled(!draft.canPreview).help("Keep the link without opening it")
            }
            if draft.source != nil && draft.offersPreview && !draft.saving {
                Button(draft.provider == .exa ? "Preview with Exa" : "Preview on My Mac") { draft.preview() }
                    .disabled(!draft.canPreview)
            }
            Spacer()
            Button("Cancel") { store.collectDraft = nil }.keyboardShortcut(.cancelAction)
            if draft.source == nil {
                Button(draft.provider == .exa ? "Preview with Exa" : "Preview on My Mac") { draft.preview() }
                    .keyboardShortcut(.defaultAction).disabled(!draft.canPreview)
            } else {
                Button("Save \(draft.kind.rawValue)") { Task { await store.saveCollect(draft) } }
                    .keyboardShortcut(.defaultAction).disabled(!draft.canSave)
            }
        }
    }
}

private struct CollectFolderPicker: View {
    let store: AppStore
    let draft: CollectDraft
    @Binding var presented: Bool
    @State private var query = ""
    @State private var folders: [NoteLocation] = []

    var body: some View {
        let request = NoteFolderQuery(store: store, query: query)
        VStack {
            TextField("Filter libraries and folders", text: $query)
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(folders, id: \.self) { folder in
                        Button {
                            draft.choose(folder)
                            presented = false
                        } label: {
                            HStack {
                                Label(store.notePath(folder), systemImage: folder.directory.isEmpty ? "books.vertical" : "folder")
                                    .lineLimit(2).truncationMode(.middle)
                                Spacer()
                                if folder == draft.location { Image(systemName: "checkmark") }
                            }.padding(4).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(folder == draft.location ? .isSelected : [])
                    }
                }
            }
        }.padding(14).frame(width: 350, height: 240)
            .task(id: request) {
                let result = await Task.detached { request.results() }.value
                if !Task.isCancelled { folders = result }
            }
    }
}

/// Keep imported Markdown inert. Selection in this read-only view is the excerpt.
private struct CollectText: NSViewRepresentable {
    let text: String
    let draft: CollectDraft

    func makeCoordinator() -> Coordinator { Coordinator(draft: draft) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        scroll.drawsBackground = false
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textColor = .labelColor
        view.string = text
        view.setAccessibilityLabel("Article preview")
        view.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {}

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let draft: CollectDraft
        init(draft: CollectDraft) { self.draft = draft }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, draft.provider == .native else { return }
            draft.excerpt = view.selectedRanges.map { (view.string as NSString).substring(with: $0.rangeValue) }.joined(separator: "\n\n")
        }
    }
}
