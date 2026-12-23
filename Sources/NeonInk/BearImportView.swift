import NeonInkCore
import SwiftUI

struct BearImportView: View {
    let store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var source: URL?
    @State private var parent: URL?
    @State private var name = "Bear Notes"
    @State private var archived = false
    @State private var trashed = false
    @State private var plan: BearConversionPlan?
    @State private var task: Task<Void, Never>?
    @State private var stopping = false
    @State private var pendingRegistration: FilesystemIdentity?
    private var published: Bool { pendingRegistration != nil || imported != nil }
    @State private var problem: String?
    @State private var imported: LibraryRecord?
    @State private var showWarnings = false

    init(store: AppStore, plan: BearConversionPlan? = nil) {
        self.store = store
        _plan = State(initialValue: plan)
        _showWarnings = State(initialValue: plan?.warnings.isEmpty == false)
    }

    private var importTitle: String {
        guard task == nil else { return "Import" }
        if imported != nil { return "Retry Saving Record" }
        return pendingRegistration != nil ? "Retry Opening" : "Import"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import from Bear").font(.title2.bold())
            if let imported {
                ContentUnavailableView("Imported \(imported.displayName)", systemImage: "folder.badge.checkmark",
                                       description: Text("Your notes are ready. Neon Ink couldn’t save the local Bear ID record."))
            } else if let plan {
                review(plan)
            } else {
                choices.disabled(task != nil)
            }
            if let problem {
                ScrollView {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 50)
            }
            Label("The new library stays private. No Inbox requests or agent access.", systemImage: "lock")
                .foregroundStyle(.secondary)
            HStack {
                if task != nil {
                    ProgressView().controlSize(.small)
                    Text(stopping ? "Stopping…" : plan == nil ? "Preparing preview…" : "Importing…")
                } else if plan != nil, !published {
                    Button("Back") {
                        plan = nil
                        problem = nil
                    }
                }
                Spacer()
                Button(published ? "Done" : "Cancel") {
                    if let task { stopping = true; task.cancel() } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(stopping || (published && task != nil))
                if let plan {
                    Button(importTitle) { commit(plan) }
                        .keyboardShortcut(.defaultAction).disabled(task != nil || plan.noteCount == 0)
                } else {
                    Button("Preview", action: preview).keyboardShortcut(.defaultAction)
                        .disabled(task != nil || source == nil || parent == nil || name.isEmpty)
                }
            }
        }
        .padding(22).frame(width: 620, height: 490)
        .interactiveDismissDisabled(task != nil)
        .onDisappear { task?.cancel() }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Convert notes to Markdown in a new folder. Your originals stay untouched.")
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    location("Source", source, selectSource: true)
                    Text("Choose a .bear2bk backup, TextBundle, Markdown file or export folder. For Markdown with attachments, choose the whole export folder.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Divider()
                    location("Save in", parent, selectSource: false)
                    HStack {
                        Text("New folder").frame(width: 80, alignment: .leading)
                        TextField("Folder name", text: $name).textFieldStyle(.roundedBorder)
                    }
                }.padding(10)
            }
            Toggle("Include archived notes", isOn: $archived)
            Toggle("Include trashed notes", isOn: $trashed)
            Spacer()
        }
    }

    private func location(_ title: String, _ url: URL?, selectSource: Bool) -> some View {
        HStack {
            Text(title).frame(width: 80, alignment: .leading)
            Text(url?.path ?? "Choose a location").foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(url?.path ?? title)
            Spacer()
            Button("Choose…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = selectSource
                panel.canCreateDirectories = false
                panel.resolvesAliases = false
                panel.prompt = "Choose"
                panel.message = selectSource ? "Choose a Bear backup, TextBundle, Markdown file or export folder." : "Choose where to create the new library."
                if panel.runModal() == .OK, let url = panel.url {
                    if selectSource { source = url } else { parent = url }
                    problem = nil
                }
            }.accessibilityLabel(selectSource ? "Choose source" : "Choose destination parent folder")
        }
    }

    @ViewBuilder private func review(_ plan: BearConversionPlan) -> some View {
        let path = plan.snapshot.destination.path
        VStack(alignment: .leading, spacing: 5) {
            Label(plan.source.lastPathComponent, systemImage: "doc").help(plan.source.path)
            Label(path, systemImage: "folder.badge.plus").help(path)
        }.lineLimit(1).truncationMode(.middle)
        VStack(alignment: .leading, spacing: 4) {
            Text("\(plan.noteCount) \(plan.noteCount == 1 ? "note" : "notes") · \(plan.attachmentCount) \(plan.attachmentCount == 1 ? "attachment" : "attachments")").fontWeight(.medium)
            Text(plan.skipped).foregroundStyle(.secondary)
            Text("Import saves this preview. Go back and preview again to include later changes.")
                .foregroundStyle(.secondary)
        }
        Picker("Preview", selection: $showWarnings) {
            Text("New folder").tag(false)
            Text("Warnings (\(plan.warnings.count))").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
        if showWarnings {
            if plan.warnings.isEmpty {
                ContentUnavailableView("No warnings", systemImage: "checkmark.circle")
            } else {
                List(plan.warnings.indices, id: \.self) { index in
                    Label(plan.warnings[index], systemImage: "exclamationmark.triangle").textSelection(.enabled)
                }.listStyle(.bordered)
            }
        } else if plan.items.isEmpty {
            ContentUnavailableView("No notes to import", systemImage: "doc",
                                   description: Text("Go back to change the inclusion options or choose another export."))
        } else {
            List(plan.items, children: \.children) { item in
                Label(item.name, systemImage: item.children == nil ? "doc" : "folder.fill")
                    .lineLimit(1).truncationMode(.middle).help(item.id)
            }.listStyle(.bordered(alternatesRowBackgrounds: true))
        }
    }

    private func preview() {
        guard let source, let parent, task == nil else { return }
        problem = nil
        task = Task {
            defer { task = nil; stopping = false }
            do {
                let result = try await BearConversionPlan.prepare(source: source, parent: parent, name: name,
                                                                  archived: archived, trashed: trashed, libraries: store.libraries)
                try Task.checkCancellation()
                showWarnings = !result.warnings.isEmpty
                plan = result
            } catch {
                if !Task.isCancelled { problem = BearConversionPlan.message(error) }
            }
        }
    }

    private func commit(_ plan: BearConversionPlan) {
        guard task == nil else { return }
        problem = nil
        task = Task {
            defer { task = nil; stopping = false }
            do {
                let library: LibraryRecord
                if let imported {
                    library = imported
                } else if let pendingRegistration {
                    library = try plan.register(in: store, identity: pendingRegistration)
                } else {
                    library = try await plan.open(in: store)
                }
                // The files are now published and the library is connected.
                // Only the private record can be retried from this point on.
                imported = library
                pendingRegistration = nil
                stopping = false
                try await store.persistence.saveBearRecord(plan.snapshot.notePathsByID, libraryID: library.id)
                dismiss()
            } catch BearConversionPlan.Problem.registration(let url, let identity) {
                pendingRegistration = identity
                problem = BearConversionPlan.Problem.registration(url, identity).localizedDescription
            } catch is CancellationError {
                return
            } catch {
                if imported == nil {
                    problem = BearConversionPlan.message(error)
                    self.plan = nil
                } else {
                    problem = "Check free space and permissions for Neon Ink’s app data, then retry saving the record."
                }
            }
        }
    }
}
