import AppKit
import NeonInkCore
import SwiftUI

/// Belongs to this run, so a refreshed preview cannot silently change
/// the destination or throw away an edited note name.
struct QuickOpenReviewChoices {
    var destination: QuickOpenOutput = .clipboard
    var location: NoteLocation?
    var name = ""
    private(set) var suggestion: String?

    mutating func suggest(_ next: String) {
        if suggestion == nil || name == suggestion { name = next }
        suggestion = next
    }
}

/// The same review surface for a local edit and an answer. Markdown is
/// always available verbatim. A preview must never load remote content.
struct QuickOpenCompositionResult: View {
    let store: AppStore
    let material: QuickOpenMaterial
    let format: QuickOpenFormat
    let output: String
    @Binding var choices: QuickOpenReviewChoices
    let refresh: () -> Void

    private var markdown: String {
        guard destination == .replace else { return format == .checklist ? QuickOpenChecklist.standalone(output) : output }
        return QuickOpenChecklist.preservingBreaks(of: material.input.text, around: output)
    }

    let back: () -> Void
    let cancel: () -> Void
    let dismiss: () -> Void

    private var destination: QuickOpenOutput { choices.destination }
    @State private var stale = false
    @State private var creation: QuickOpenCreation?
    @State private var checked: NewFile?
    @State private var error: String?
    @State private var saving = false
    @State private var retry = 0
    @State private var showSource = false

    private struct NewFile: Equatable {
        let location: NoteLocation
        let name: String
    }

    private var newFile: NewFile? {
        guard destination == .newNote, let location = choices.location, locations.contains(location) else { return nil }
        return NewFile(location: location, name: choices.name)
    }

    private var label: String {
        switch destination {
        case .replace: "Replace Selection"
        case .current: material.current?.selection == nil ? "Open & Append" : "Append to Note"
        case .privateDraft: "Keep Draft"
        case .newNote: "Create Note"
        case .clipboard: "Copy"
        }
    }

    private var ready: Bool {
        guard !saving, material.outputs(for: format).contains(destination),
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if stale && destination != .clipboard && destination != .privateDraft { return false }
        switch destination {
        case .current: return material.current?.writable == true
        case .replace: return material.outputs(for: format).contains(.replace)
        case .newNote: return creation != nil && newFile == checked
        default: return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button("Back", systemImage: "chevron.left", action: back)
                    .labelStyle(.iconOnly).buttonStyle(.plain).keyboardShortcut(.cancelAction).help("Back (Esc)")
                Text(format == .original ? "Preview" : format.title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Preview", selection: $showSource) {
                    Text("Note").tag(false)
                    Text("Markdown").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 172)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if destination == .replace {
                        Text("Selected text").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        Text(verbatim: material.input.text).foregroundStyle(.secondary)
                        Divider()
                        Text("Replacement").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    } else if destination == .current, let current = material.current, !current.text.isEmpty {
                        Text("End of the note").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        Text(verbatim: (current.text.count > 240 ? "…" : "") + String(current.text.suffix(240)))
                            .foregroundStyle(.secondary)
                        Divider()
                        Text("What you’ll add").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                    if showSource {
                        Text(verbatim: destination == .current ? material.current?.addition(markdown) ?? markdown : markdown)
                            .font(.system(.body, design: .monospaced))
                    } else {
                        QuickOpenNotePreview(markdown: markdown)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 6)
            }
            .frame(minHeight: 96, maxHeight: .infinity)
            Divider()
            Picker("Destination", selection: $choices.destination) {
                if !material.outputs(for: format).contains(destination) {
                    Text("Choose a destination…").tag(destination).disabled(true)
                }
                ForEach(material.outputs(for: format), id: \.self) { choice in Text(choice.label).tag(choice) }
            }
            .onChange(of: destination) { error = nil }
            destinationDetails
            if format == .checklist || format == .meeting, material.input.canReplace, !material.outputs(for: format).contains(.replace) {
                Text("To replace text with a list, select complete lines.").font(.callout).foregroundStyle(.secondary)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Couldn’t finish. \(error)")
            }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                if stale {
                    Button(material.input.id == nil ? "Refresh Preview" : "Refresh Selection", action: refresh).keyboardShortcut("r")
                } else if error != nil, newFile != nil {
                    Button("Check Again") { retry += 1 }.keyboardShortcut("r")
                }
                Spacer()
                Button("Cancel", action: cancel)
                Button(label) {
                    guard ready, !QuickOpenSheet.repeatingKey else { return }
                    saving = true
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!ready)
            }
        }
        .padding(18)
        .frame(height: 440)
        .disabled(saving)
        .task(id: FileCheck(file: newFile, retry: retry)) { await checkNewFile(newFile) }
        .task(id: saving) { if saving { await apply() } }
    }

    @ViewBuilder private var destinationDetails: some View {
        switch destination {
        case .replace, .current:
            if let note = material.current {
                Text(verbatim: "\(store.libraryLabel(for: note.id.libraryID)) / \(note.id.relativePath)")
                    .lineLimit(2).truncationMode(.middle).font(.callout).foregroundStyle(.secondary)
            }
        case .newNote:
            if store.creationLibraries.isEmpty {
                Text("Connect a folder first, or keep a private draft.").foregroundStyle(.secondary)
            } else {
                Picker("Folder", selection: $choices.location) {
                    Text("Choose a folder…").tag(nil as NoteLocation?)
                    if let location = choices.location, !locations.contains(location) {
                        Text("Folder unavailable").tag(Optional(location)).disabled(true)
                    }
                    ForEach(locations, id: \.self) { folder in
                        let name = store.libraryLabel(for: folder.library.id)
                        Text(verbatim: folder.directory.isEmpty ? name : "\(name) / \(folder.directory)").tag(Optional(folder))
                    }
                }
                TextField("Note name", text: $choices.name).textFieldStyle(.roundedBorder)
                if let creation, checked == newFile {
                    Text(verbatim: "\(creation.libraryName) / \(creation.relativePath)")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
            }
        case .privateDraft:
            Text("Keep a copy on this Mac, outside your libraries.").foregroundStyle(.secondary).font(.callout)
        case .clipboard:
            Text("Copy as Markdown. Your notes stay as they are.").foregroundStyle(.secondary).font(.callout)
        }
    }

    private var locations: [NoteLocation] {
        var folders = store.creationLibraries.map { NoteLocation($0) }
        if let folder = store.noteDestination(for: nil), !folder.directory.isEmpty {
            folders.insert(folder, at: 0)
        }
        return folders
    }

    private struct FileCheck: Equatable {
        let file: NewFile?
        let retry: Int
    }

    private func checkNewFile(_ request: NewFile?) async {
        checked = nil
        creation = nil
        error = nil
        guard let request, !request.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do {
            try await Task.sleep(for: .milliseconds(180))
            let preview = try await QuickOpenCreation.preview(request.location, name: request.name, in: store)
            guard !Task.isCancelled, request == newFile else { return }
            checked = request
            creation = preview
        } catch {
            guard !Task.isCancelled, request == newFile else { return }
            self.error = error.localizedDescription
        }
    }

    private func apply() async {
        defer { saving = false }
        do {
            try Task.checkCancellation()
            if destination != .clipboard, destination != .privateDraft {
                try await material.validateSource(in: store)
            }
            switch destination {
            case .replace:
                guard let source = material.source, material.outputs(for: format).contains(.replace) else { throw CommandDestination.Failure.editor }
                try await source.replaceSelection(with: markdown, in: store, action: "Replace Selection")
            case .current:
                guard let note = material.current, store.currentDocumentID == note.id else { throw CommandDestination.Failure.changed }
                try await note.append(markdown, in: store)
            case .newNote:
                guard let creation, checked == newFile else { throw CommandDestination.Failure.changed }
                _ = try await creation.create(markdown, in: store)
            case .privateDraft:
                try QuickOpenCreation.keepDraft(markdown, in: store)
            case .clipboard:
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                guard pasteboard.setString(markdown, forType: .string) else {
                    error = "Couldn’t copy the text. Select it in the preview and press ⌘C."
                    return
                }
            }
            dismiss()
        } catch is CancellationError {
        } catch {
            stale = (error as? CommandDestination.Failure) == .changed
            if destination == .newNote { creation = nil }
            self.error = error.localizedDescription
        }
    }
}
