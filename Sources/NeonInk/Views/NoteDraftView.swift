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

    var body: some View {
        let colors = store.activeColors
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 10) {
                Label("Draft", systemImage: "square.and.pencil").fontWeight(.medium)
                if let error = store.noteDrafts.recoveryError {
                    Label(error, systemImage: "exclamationmark.triangle").lineLimit(2).help(error)
                    Button("Retry") { Task { await store.noteDrafts.retryRecovery() } }.buttonStyle(.link)
                } else if let error = draft.accessError ?? draft.warning {
                    Button { draft.editingPath = true } label: {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .lineLimit(2).truncationMode(.middle)
                    }.buttonStyle(.link).help(error)
                } else {
                    Text(draft.probe != nil ? "Checking folder…" : "Private until saved")
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                Spacer(minLength: 0)
                Text("Live").foregroundStyle(colors.mutedText.swiftUIColor)
                Button("Discard Draft", systemImage: "trash") { discard = true }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Discard Draft…").disabled(draft.saving)
                    .confirmationDialog("Discard this private draft?", isPresented: $discard) {
                        Button("Discard Draft", role: .destructive) {
                            guard store.noteDrafts.active === draft, !draft.saving else { return }
                            store.noteDrafts.items.removeAll { $0 === draft }
                            store.noteDrafts.history.removeAll { $0 == draft.id }
                            store.returnFromDraft()
                        }
                    }
            }.font(.callout).foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 14).padding(.vertical, 8)
        }.background(colors.readerBackground.swiftUIColor)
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
                    Text(draft.filename).font(.headline)
                    Text(path).font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2)
            }
        }
        .buttonStyle(.plain).disabled(draft.saving)
        .accessibilityLabel("Edit draft filename and folder, \(draft.filename), \(path)")
        .help("\(path) › \(draft.filename)")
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
        VStack(alignment: .leading, spacing: 9) {
            Text("Filename").font(.headline)
            TextField(NoteBuffer.suggestion(draft.buffer.text), text: $draft.buffer.name)
                .focused($naming).onSubmit { draft.editingPath = false }
                .accessibilityLabel("Filename override")
            Text("Saves as \(draft.filename)").font(.callout).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
            if draft.available != draft.proposed && !draft.buffer.name.isEmpty {
                Button("Use \(draft.available)") { draft.buffer.name = draft.available }
            }
            let base = (draft.filename as NSString).deletingPathExtension as NSString
            if DocumentFormat.from(fileExtension: base.pathExtension) == .html {
                Button("Remove .\(base.pathExtension)") { draft.buffer.name = base.deletingPathExtension + "." + (draft.filename as NSString).pathExtension }
            }
            if let warning = draft.warning { Text(warning).foregroundStyle(.secondary) }
            Divider()
            Text(store.notePath(draft.buffer.location)).font(.headline).lineLimit(2).truncationMode(.middle)
            if let error = draft.accessError { Text(error).foregroundStyle(.secondary) }
            TextField("Filter libraries and folders", text: $query)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !store.noteDrafts.recent.isEmpty && query.isEmpty {
                        Text("Recent").font(.caption).foregroundStyle(.secondary)
                        ForEach(store.noteDrafts.recent.filter { store.creationLibraries.contains(where: $0.matches) }, id: \.self) { row($0) }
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

    var body: some View {
        let drafts = store.noteDrafts
        let colors = store.activeColors
        VStack(spacing: 4) {
            if let current = drafts.active {
                Button { current.focus() } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(current.filename).font(.body.weight(.semibold))
                            Text(store.notePath(current.buffer.location)).font(.callout)
                        }.lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text("Draft").font(.caption.weight(.semibold))
                    }.foregroundStyle(colors.text.swiftUIColor).padding(9)
                        .background(colors.rowBackground(selected: true, hovered: false), in: RoundedRectangle(cornerRadius: 8))
                }.buttonStyle(.plain).accessibilityAddTraits(.isSelected)
            }
            let other = drafts.items.filter { $0 !== drafts.active }
            if !other.isEmpty {
                Menu("Resume Draft (\(other.count))") {
                    ForEach(other) { draft in
                        Button("\(draft.filename) — \(store.notePath(draft.buffer.location))") { store.showNote(draft) }
                    }
                }.menuStyle(.borderlessButton)
            }
        }.padding(7)
    }
}
