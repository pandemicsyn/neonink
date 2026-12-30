import AppKit
import NeonInkCore
import SwiftUI

/// Belongs to this run, so a refreshed preview cannot silently change
/// the destination or throw away an edited note name.
struct QuickOpenReviewChoices {
    var destination: QuickOpenOutput = .undecided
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
    let command: SavedCommand?
    let date: Date
    @Binding var choices: QuickOpenReviewChoices
    @Binding var stale: Bool
    @Binding var destinationChanged: Bool
    let refreshTitle: String
    let refresh: () -> Void
    let refreshDestination: () async -> Void
    let saveAs: (() -> Void)?

    private var markdown: String {
        material.markdown(output, format: format, command: command, to: destination, date: date)
    }

    private var outputs: [QuickOpenOutput] { material.outputs(for: format, command: command) }

    /// The existing note this result would be added to.
    private var target: CommandDestination? {
        switch destination {
        case .current: material.current
        case .chosen: material.chosen?.note
        default: nil
        }
    }

    let back: () -> Void
    let cancel: () -> Void
    let dismiss: () -> Void

    private var destination: QuickOpenOutput { choices.destination }
    @State private var destinationCheck = 0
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

    private var label: String? {
        switch destination {
        case .replace: "Replace Selection"
        case .current, .chosen: target?.selection == nil ? "Open & Add" : "Add to Note"
        case .privateDraft: "Keep Unsaved Note"
        case .newNote: "Create Note"
        case .clipboard: "Copy"
        case .undecided: nil
        }
    }

    /// A finished result can still be rescued locally after a failed edit.
    /// Feedback is tied to the specific shared thread the reader reviewed.
    private var requiresSource: Bool { material.input.requiresSource(for: destination) }

    /// Back to Result recreates this view. Keep the reason for a blocked edit visible.
    private var warning: String? {
        if let error { return error }
        if stale, requiresSource {
            if case .feedback = material.input { return QuickOpenFeedbackInput.Unavailable.changed.localizedDescription }
            return CommandDestination.Failure.changed.localizedDescription
        }
        if destinationChanged, destination == .chosen { return "The chosen note changed. Check it again before you add this." }
        return nil
    }

    private var ready: Bool {
        guard !saving, outputs.contains(destination),
              !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if stale && requiresSource { return false }
        switch destination {
        case .current: return material.current?.writable == true
        case .chosen: return !destinationChanged
        case .newNote: return creation != nil && newFile == checked
        default: return true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button("Back", systemImage: "chevron.left", action: back)
                    .labelStyle(.iconOnly).buttonStyle(.plain).keyboardShortcut(.cancelAction).help("Back (Esc)")
                Text(verbatim: command?.name ?? (format == .original ? "Preview" : format.title))
                    .font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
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
                        // Keep the proposed change in view even for long selections.
                        let original = material.input.text
                        if original.utf8.count > 160 || original.filter(\.isNewline).count > 2 {
                            DisclosureGroup("Selected text") { Text(verbatim: original) }
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Selected text").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                            Text(verbatim: original).foregroundStyle(.secondary)
                        }
                        Divider()
                        Text("Replacement").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    } else if let target, !target.text.isEmpty {
                        DisclosureGroup {
                            let tail = target.text.suffix(240)
                            Text(verbatim: (tail.startIndex == target.text.startIndex ? "" : "…") + tail)
                                .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        } label: {
                            Text("End of \(target.id.fileName)").lineLimit(1).truncationMode(.middle)
                        }
                        .foregroundStyle(.secondary).id(target.id)
                        Text("What you’ll add").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                    if markdown.isEmpty {
                        Text("This note has only properties. Choose a new note, an unsaved note or the clipboard to keep them.")
                    } else if showSource {
                        Text(verbatim: target?.addition(markdown) ?? markdown)
                            .font(.system(.body, design: .monospaced))
                    } else if case .feedback(let input) = material.input, command?.format == .original {
                        QuickOpenFeedbackComparison(input: input)
                    } else {
                        QuickOpenNotePreview(markdown: markdown,
                                             sourceLink: command?.includeSource == true ? material.input.sourceLink : nil,
                                             sourceName: material.input.id?.fileName)
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 6)
            }
            .frame(minHeight: 96, maxHeight: .infinity)
            Divider()
            if destination != .undecided, outputs != [destination] { destinationPicker }
            destinationDetails
            if command == nil || command?.destination == .ask,
               command?.needsWholeLines ?? (format == .checklist || format == .meeting),
               material.outputs.contains(.replace), !outputs.contains(.replace) {
                Text("To replace text in this format, select whole lines.").font(.callout).foregroundStyle(.secondary)
            }
            if let error = warning {
                Text(error).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    secondaryActions
                    Spacer()
                    primaryActions
                }
                VStack(spacing: 8) {
                    HStack {
                        secondaryActions
                        Spacer()
                    }
                    HStack {
                        Spacer()
                        primaryActions
                    }
                }
            }
        }
        .padding(18)
        .frame(height: 440)
        .disabled(saving)
        .task(id: FileCheck(file: newFile, retry: retry)) { await checkNewFile(newFile) }
        .task(id: saving) { if saving { await apply() } }
        .task(id: destinationCheck) {
            guard destinationCheck > 0 else { return }
            await refreshDestination()
            guard !Task.isCancelled else { return }
            destinationChanged = false
            error = nil
        }
    }

    private var destinationPicker: some View {
        Picker("Destination", selection: $choices.destination) {
            if !outputs.contains(destination) {
                Text(QuickOpenOutput.undecided.label).tag(destination).disabled(true)
            }
            ForEach(outputs, id: \.self) { choice in Text(choice.label).tag(choice) }
        }
        .onChange(of: destination) { error = nil }
    }

    @ViewBuilder private var secondaryActions: some View {
        if destination == .undecided { destinationPicker.labelsHidden() }
        if saving { ProgressView().controlSize(.small) }
        if stale, requiresSource {
            Button(refreshTitle, action: refresh).keyboardShortcut("r")
        } else if destination == .chosen, destinationChanged || error != nil || !outputs.contains(.chosen) {
            Button("Check Again") { destinationCheck += 1 }.keyboardShortcut("r")
        } else if error != nil, newFile != nil {
            Button("Check Again") { retry += 1 }.keyboardShortcut("r")
        }
        if let saveAs { Button("Save as Command…", action: saveAs).fixedSize() }
    }

    @ViewBuilder private var primaryActions: some View {
        Button("Cancel", action: cancel)
        if let label {
            Button(label) {
                guard ready, !QuickOpenSheet.repeatingKey else { return }
                saving = true
            }
            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!ready).fixedSize()
        }
    }

    private func path(_ id: DocumentID) -> some View {
        Text(verbatim: "\(store.libraryLabel(for: id.libraryID)) / \(id.relativePath)")
            .lineLimit(2).truncationMode(.middle).font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var destinationDetails: some View {
        switch destination {
        case .replace, .current:
            if let note = material.current { path(note.id) }
            if !outputs.contains(destination) {
                Text(material.current == nil ? "Open a Markdown note first, or choose another destination."
                    : "You can’t add to this note right now. Choose another destination.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .chosen:
            if let chosen = material.chosen {
                path(chosen.id)
                if let issue = chosen.issue {
                    Text(verbatim: issue).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        case .undecided:
            EmptyView()
        case .newNote:
            if store.creationLibraries.isEmpty {
                Text("Add a library first, or keep an unsaved note.").foregroundStyle(.secondary)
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
            Text("Keep a copy on this Mac, outside your libraries. You can save it to a folder later.").foregroundStyle(.secondary).font(.callout)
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
        var sourceChecked = false
        do {
            try Task.checkCancellation()
            if requiresSource {
                try await material.validateSource(in: store)
            }
            sourceChecked = true
            switch destination {
            case .replace:
                guard let source = material.source, outputs.contains(.replace) else { throw CommandDestination.Failure.editor }
                try await source.replaceSelection(with: markdown, in: store, action: "Replace Selection")
            case .current:
                guard let note = material.current, store.currentDocumentID == note.id else { throw CommandDestination.Failure.changed }
                try await note.append(markdown, in: store)
            case .chosen:
                guard let command else { throw CommandDestination.Failure.changed }
                try await material.append(markdown, toChosen: command, in: store)
            case .undecided:
                return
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
            let changed = (error as? CommandDestination.Failure) == .changed
            // Keep a finished answer when only the note it's going to changed.
            if changed && sourceChecked && destination == .chosen {
                destinationChanged = true
            } else if changed && requiresSource {
                stale = true
            }
            if destination == .newNote { creation = nil }
            self.error = changed && (requiresSource || destination == .chosen) ? nil : error.localizedDescription
        }
    }
}
