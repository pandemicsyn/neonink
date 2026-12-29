import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

extension AppStore {
    func notePath(_ location: NoteLocation?) -> String {
        guard let location else { return "Choose Folder" }
        let label = library(for: location.library.id) == nil ? location.library.displayName : libraryLabel(for: location.library.id)
        return ([label] + location.directory.unicodeScalars.split(separator: "/").map(String.init)).joined(separator: " › ")
    }
}

struct NoteDraftView: View {
    let store: AppStore
    @Bindable var draft: NoteDraft
    @State private var undo = EditorUndoController()
    @State private var discard = false
    @State private var showRecoveryDetails = false

    var body: some View {
        let colors = store.activeColors
        let folderName = store.noteFolderName(draft.buffer.location)
        // A provisional filename must never grant access to a library's assets.
        let root = URL(fileURLWithPath: "/dev/null").appendingPathComponent(draft.id.uuidString)
        VStack(spacing: 0) {
            GeometryReader { proxy in
                HStack(spacing: 8) {
                    MarkdownFormattingControls(width: proxy.size.width, isEditable: !draft.saving, colors: colors,
                                               undoController: undo) { command in
                        draft.focus()
                        _ = draft.editor?.applyMarkdownCommand(command)
                    }
                    Spacer(minLength: 0)
                    Button(draft.saving ? "Saving…" : "Save", systemImage: "square.and.arrow.down") {
                        Task { await store.saveNote(draft) }
                    }.labelStyle(.titleAndIcon).buttonStyle(.borderedProminent)
                        .disabled(draft.saving).help("Save Markdown note (⌘S)")
                }.controlSize(.small).labelStyle(.iconOnly)
                    .padding(.horizontal, 12).frame(maxHeight: .infinity)
            }.frame(height: 38).background(colors.windowBackground.swiftUIColor)
            Divider()
            EditorTextViewBridge(
                text: $draft.buffer.text, selection: $draft.buffer.selection, documentID: draft.id.uuidString,
                isEditable: !draft.saving, themeSnapshot: store.activeThemeSnapshot,
                previewDocument: LivePreviewDocument(fileURL: root.appendingPathComponent("Draft.md"), libraryRoot: root),
                accessibilityLabel: "Live Preview editor for new note",
                accessibilityHelp: MarkdownSourceTextView.draftAccessibilityHelp,
                initialFocus: { [weak draft, weak store] view in
                    guard let draft, let store, store.noteDrafts.active === draft, draft.editor !== view else { return }
                    draft.editor = view
                    view.onCancelDraft = { [weak draft, weak store] in
                        guard let draft, let store, store.noteDrafts.active === draft, !draft.editingPath else { return }
                        store.returnFromDraft()
                    }
                    if let point = draft.scrollOrigin { view.enclosingScrollView?.contentView.scroll(to: point) }
                    draft.scrollOrigin = nil
                    if store.creation == nil { draft.focus() }
                }, undoController: undo,
                onSaveShortcut: { Task { await store.saveNote(draft) } },
                onReturnToReaderShortcut: { store.returnFromDraft() }
            )
            .environment(\.completionSource, store.completionSource(for: draft.buffer.location.map {
                DocumentID(libraryID: $0.library.id, relativePath: ($0.directory as NSString).appendingPathComponent(draft.id.uuidString + ".md"))
            }))
            .environment(\.writingHistory, store.usage)
            .environment(\.suggestionSource, store.suggestionSource(for: draft))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { undo.textView?.attachments = .draft(draft, store: store) }
            .onDisappear { undo.textView?.attachments = nil }
            Divider()
            if let receipt = draft.attachmentReceipts.latest, draft.attachmentReceipts.isExpanded {
                AttachmentReceiptCard(receipt: receipt, receipts: draft.attachmentReceipts, colors: colors) {
                    Task { await store.showInFinder(receipt) }
                }
                Divider()
            }
            if let error = store.noteDrafts.recoveryError {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .accessibilityHidden(true)
                    Text(error)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if let path = store.noteDrafts.recoveryDetailPath {
                        Button("Details") { showRecoveryDetails.toggle() }
                            .buttonStyle(.link)
                            .fixedSize()
                            .popover(isPresented: $showRecoveryDetails) {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("Note recovery file").font(.headline)
                                    Text(verbatim: path)
                                        .font(.callout.monospaced())
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(12)
                                .frame(width: 340, alignment: .leading)
                            }
                    }
                    Button("Retry") { Task { await store.noteDrafts.retryRecovery() } }
                        .buttonStyle(.link)
                        .fixedSize()
                }
                .font(.callout).foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 14).padding(.vertical, 8)
                Divider()
            }
            HStack(spacing: 10) {
                Label("Unsaved Note", systemImage: "square.and.pencil").fontWeight(.medium)
                if !draft.editingPath, let error = draft.accessError ?? draft.warningMessage(folderName: folderName) {
                    Button { draft.editingPath = true } label: {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .lineLimit(2).truncationMode(.middle)
                    }.buttonStyle(.link).help(error)
                } else if !draft.editingPath, let notice = draft.suggestionNotice {
                    Button { draft.editingPath = true } label: {
                        Text(notice).lineLimit(2).truncationMode(.middle)
                    }.buttonStyle(.plain).foregroundStyle(colors.mutedText.swiftUIColor).help(notice)
                } else {
                    Text(draft.probe != nil ? "Checking folder…" : "Only in Neon Ink until you save")
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                Spacer(minLength: 0)
                if let receipt = draft.attachmentReceipts.latest {
                    ViewThatFits(in: .horizontal) {
                        AttachmentReceiptButton(receipt: receipt, receipts: draft.attachmentReceipts, colors: colors)
                        AttachmentReceiptButton(receipt: receipt, receipts: draft.attachmentReceipts, colors: colors, showsTitle: false)
                    }
                }
                Text("Live").foregroundStyle(colors.mutedText.swiftUIColor)
                Button("Discard Note", systemImage: "trash") { discard = true }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Discard Note…").disabled(draft.saving)
                    .confirmationDialog("Discard this unsaved note?", isPresented: $discard) {
                        Button("Discard Note", role: .destructive) {
                            guard store.noteDrafts.active === draft, !draft.saving else { return }
                            store.noteDrafts.items.removeAll { $0 === draft }
                            store.noteDrafts.history.removeAll { $0 == draft.id }
                            store.returnFromDraft()
                        }
                    } message: {
                        Text("This won’t delete any files in your library.")
                    }
            }.font(.callout).foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 14).padding(.vertical, 8)
        }.background(colors.readerBackground.swiftUIColor)
    }
}

struct DraftRecoveryNoticeSheet: View {
    let notice: NoteDrafts.RecoveryNotice
    let onDismiss: () -> Void
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(notice.title).font(.headline)
            Text(notice.message)
                .fixedSize(horizontal: false, vertical: true)
            if let path = notice.detailPath {
                DisclosureGroup("Details", isExpanded: $showDetails) {
                    Text(verbatim: path)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
            }
            HStack {
                if let url = notice.revealURL {
                    Button("Show in Finder") {
                        if NoteDrafts.isVerifiedRegularFile(url) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    }
                }
                Spacer()
                Button("OK", action: onDismiss)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

struct NoteDraftTitle: View {
    let store: AppStore
    @Bindable var draft: NoteDraft

    var body: some View {
        let path = store.notePath(draft.buffer.location)
        Button { draft.editingPath.toggle() } label: {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(draft.displayTitle).font(.headline)
                    Text(path).font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .buttonStyle(.plain).disabled(draft.saving)
        .accessibilityLabel("Edit draft file name and folder, \(draft.displayTitle), \(path)")
        .help("\(path) › \(draft.displayTitle)")
        .popover(isPresented: $draft.editingPath) {
            NotePathPicker(store: store, draft: draft)
                .onDisappear { if store.noteDrafts.active === draft, store.creation == nil { draft.focus() } }
        }
    }
}

/// Capture the actual folder sets for the task key. Unrelated document scans
/// don't disturb the picker, but new folders and changes in access refresh it.
struct NoteFolderQuery: Equatable, Sendable {
    private struct Source: Equatable, Sendable {
        let root: NoteLocation
        let label: String
        let paths: Set<String>
    }

    private let sources: [Source]
    let query: String

    @MainActor
    init(store: AppStore, query: String) {
        self.query = query
        sources = store.creationLibraries.map {
            Source(root: NoteLocation($0), label: store.libraryLabel(for: $0.id), paths: store.latestSnapshotsByLibrary[$0.id]?.folders ?? [])
        }
    }

    func recentLocations(_ recent: [NoteLocation]) -> [NoteLocation] {
        guard query.isEmpty else { return [] }
        return recent.filter { location in sources.contains { location.matches($0.root.library) } }
    }

    func results() -> [NoteLocation] {
        sources.flatMap { source in
            ([""] + source.paths.sorted()).compactMap { path -> NoteLocation? in
                guard query.isEmpty || (source.label + "/" + path).localizedCaseInsensitiveContains(query)
                    || (source.root.library.displayName + "/" + path).localizedCaseInsensitiveContains(query) else { return nil }
                return path.isEmpty ? source.root : NoteLocation(source.root.library, path)
            }
        }
    }
}

private struct NotePathPicker: View {
    let store: AppStore
    @Bindable var draft: NoteDraft
    @State private var query = ""
    @State private var folders: [NoteLocation] = []
    @FocusState private var naming: Bool

    var body: some View {
        let request = NoteFolderQuery(store: store, query: query)
        let recent = request.recentLocations(store.noteDrafts.recent)
        let folderName = store.noteFolderName(draft.buffer.location)
        VStack(alignment: .leading, spacing: 9) {
            Text("File name").font(.headline)
            TextField(NoteBuffer.suggestion(draft.buffer.text), text: $draft.buffer.name)
                .focused($naming).onSubmit { draft.editingPath = false }
                .accessibilityLabel("File name")
            if !draft.isNameBlocked, draft.suggestionNotice == nil {
                Text("Saves as \(draft.filename)").font(.callout).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            }
            if let warning = draft.nameWarning(folderName: folderName) {
                Text(warning).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let notice = draft.suggestionNotice {
                Text(notice).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if draft.hasManualConflict {
                Button("Use \(draft.available)") { draft.buffer.name = draft.available }
            }
            if let suggestion = draft.markdownExtensionSuggestion {
                Text("New notes use Markdown.").font(.callout).foregroundStyle(.secondary)
                Button("Use \(suggestion)") { draft.buffer.name = suggestion }
            }
            Divider()
            Text(store.notePath(draft.buffer.location)).font(.headline).lineLimit(2).truncationMode(.middle)
            if let folderMessage = draft.folderWarning {
                Text(folderMessage).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if store.canReconnectDraftLibrary(draft), let libraryID = draft.buffer.location?.library.id {
                Button("Reconnect Library…") {
                    draft.editingPath = false
                    store.presentReconnectPanel(for: libraryID)
                }
            }
            TextField("Filter libraries and folders", text: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !recent.isEmpty {
                        Text("Recent").font(.caption).foregroundStyle(.secondary)
                        ForEach(recent, id: \.self) { row($0) }
                        Divider()
                    }
                    ForEach(folders, id: \.self) { row($0) }
                }
            }.frame(height: 190)
            HStack {
                if !draft.buffer.name.isEmpty { Button("Use First Line") { draft.buffer.name = "" } }
                Spacer()
                Button("Done") { draft.editingPath = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 340)
            .onAppear { naming = draft.buffer.location != nil }
            .onChange(of: draft.focusNameRequest) { _, _ in
                if draft.buffer.location != nil { naming = true }
            }
            .task(id: request) {
                let result = await Task.detached { request.results() }.value
                if !Task.isCancelled { folders = result }
            }
    }

    private func row(_ location: NoteLocation) -> some View {
        Button {
            store.locate(draft, at: location)
            draft.editingPath = false
        } label: {
            HStack {
                Image(systemName: location.directory.isEmpty ? "books.vertical" : "folder")
                Text(store.notePath(location)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if location == draft.buffer.location { Image(systemName: "checkmark") }
            }.padding(5).contentShape(Rectangle())
        }.buttonStyle(.plain).help(store.notePath(location))
    }
}

struct NoteDraftRows: View {
    let store: AppStore

    struct Row: Identifiable {
        let draft: NoteDraft
        var title: String
        let path: String

        var id: UUID { draft.id }
        var menuLabel: String { "\(title) — \(path)" }
    }

    /// Number the full list before separating the active note from the menu.
    var rows: [Row] {
        var rows = store.noteDrafts.items.map { draft in
            Row(draft: draft, title: draft.displayTitle, path: store.notePath(draft.buffer.location))
        }
        let groups = Dictionary(grouping: rows.indices) { rows[$0].menuLabel }
        for indices in groups.values where indices.count > 1 {
            for (offset, index) in indices.enumerated() {
                rows[index].title += " (Copy \(offset + 1))"
            }
        }
        return rows
    }

    var body: some View {
        let active = store.noteDrafts.active
        let rows = self.rows
        let colors = store.activeColors
        VStack(spacing: 4) {
            if let current = rows.first(where: { $0.draft === active }) {
                Button { current.draft.focus() } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(current.title).font(.body.weight(.semibold))
                            Text(current.path).font(.callout)
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text("Unsaved Note").font(.caption.weight(.semibold))
                    }.foregroundStyle(colors.text.swiftUIColor).padding(9)
                        .background(colors.rowBackground(selected: true, hovered: false), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).accessibilityAddTraits(.isSelected)
            }
            let other = rows.filter { $0.draft !== active }
            if !other.isEmpty {
                Menu("Resume Note (\(other.count))") {
                    ForEach(other) { row in
                        Button(row.menuLabel) { store.showNote(row.draft) }
                    }
                }.menuStyle(.borderlessButton)
            }
        }.padding(7)
    }
}
