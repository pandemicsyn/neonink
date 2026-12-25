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
    @State private var problem: BearProblemNotice?
    @State private var showProblemDetails = false
    @State private var canRevealStage = false
    @State private var imported: LibraryRecord?
    @State private var showWarnings = false

    init(store: AppStore, plan: BearConversionPlan? = nil) {
        self.store = store
        _plan = State(initialValue: plan)
        _showWarnings = State(initialValue: plan?.warnings.isEmpty == false)
    }

    private var importTitle: String {
        BearImportCopy.actionTitle(
            hasImportedLibrary: imported != nil,
            hasPendingRegistration: pendingRegistration != nil
        )
    }

    private var progressTitle: String {
        if stopping { return "Stopping…" }
        if imported != nil { return "Saving list…" }
        if pendingRegistration != nil { return "Adding library…" }
        return plan == nil ? "Preparing preview…" : "Importing…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from Bear").font(.title2.bold())
            if let imported {
                ContentUnavailableView(
                    "Imported \(imported.displayName)",
                    systemImage: "folder.badge.checkmark",
                    description: Text(BearImportCopy.recordMissingDescription)
                )
            } else if let plan {
                review(plan)
            } else {
                // Keep the action buttons and privacy notice visible when a
                // longer error or a chosen path needs more room.
                ScrollView {
                    choices.padding(3)
                }
                .scrollBounceBehavior(.basedOnSize)
                .disabled(task != nil)
            }
            if let problem {
                problemView(problem)
            }
            Label(BearImportCopy.privacyNotice, systemImage: "lock")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if task != nil {
                    ProgressView().controlSize(.small)
                    Text(progressTitle)
                } else if imported != nil {
                    Text(BearImportCopy.recordRetryNote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if plan != nil, !published {
                    Button("Back") {
                        plan = nil
                        setProblem(nil)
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
        .onChange(of: name) {
            if problem != nil { setProblem(nil) }
        }
        .onDisappear { task?.cancel() }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(BearImportCopy.reassurance)
                .fixedSize(horizontal: false, vertical: true)
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    location(source, selectSource: true, highlighted: false)
                    Text(BearImportCopy.attachmentTip)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    location(parent, selectSource: false, highlighted: problem?.highlightSaveIn == true)
                    HStack {
                        Text("New folder").frame(width: 88, alignment: .leading)
                        TextField("Folder name", text: $name).textFieldStyle(.roundedBorder)
                    }
                }.padding(8)
            }
            HStack(spacing: 18) {
                Toggle("Include archived notes", isOn: $archived)
                Toggle("Include notes in the Trash", isOn: $trashed)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func location(_ url: URL?, selectSource: Bool, highlighted: Bool) -> some View {
        let label = BearImportCopy.pickerLabel(selectSource: selectSource)
        let placeholder = BearImportCopy.pickerPlaceholder(selectSource: selectSource)
        return HStack(alignment: .center, spacing: 8) {
            Text(label).frame(width: 88, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(url?.lastPathComponent ?? placeholder)
                    .foregroundStyle(url == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(url?.path ?? placeholder)
                if let url {
                    Text(url.path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(url.path)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(BearImportCopy.pickerButtonTitle(selectSource: selectSource)) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = selectSource
                panel.canCreateDirectories = false
                panel.resolvesAliases = false
                panel.prompt = "Choose"
                panel.message = BearImportCopy.pickerPanelMessage(selectSource: selectSource)
                if panel.runModal() == .OK, let url = panel.url {
                    if selectSource { source = url } else { parent = url }
                    setProblem(nil)
                }
            }
            .fixedSize()
            .accessibilityLabel(BearImportCopy.pickerAccessibilityLabel(selectSource: selectSource))
            .accessibilityValue(BearImportCopy.pickerAccessibilityValue(for: url))
        }
        .background {
            if highlighted {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.orange.opacity(0.12))
                    .strokeBorder(Color.orange.opacity(0.6), lineWidth: 1)
                    .padding(-5)
            }
        }
    }

    @ViewBuilder private func review(_ plan: BearConversionPlan) -> some View {
        let path = plan.snapshot.destination.path
        VStack(alignment: .leading, spacing: 5) {
            Label(plan.source.lastPathComponent, systemImage: "doc").help(plan.source.path)
            Label(path, systemImage: "folder.badge.plus").help(path).textSelection(.enabled)
        }.lineLimit(1).truncationMode(.middle)
        VStack(alignment: .leading, spacing: 4) {
            Text(plan.summary).fontWeight(.medium)
            if let skipped = plan.skipped {
                Text(skipped).foregroundStyle(.secondary)
            }
            Text(BearImportCopy.previewNotice)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Picker("Preview", selection: $showWarnings) {
            Text("New folder").tag(false)
            Text("Warnings (\(plan.warnings.count))").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
        if showWarnings {
            if plan.warnings.isEmpty {
                ContentUnavailableView("No warnings", systemImage: "checkmark.circle")
            } else {
                List(plan.warnings) { warning in
                    warningRow(warning)
                }.listStyle(.bordered)
            }
        } else if plan.items.isEmpty {
            ContentUnavailableView("No notes to import", systemImage: "doc",
                                   description: Text(plan.emptySelectionMessage))
        } else {
            List(plan.items, children: \.children) { item in
                Label(item.name, systemImage: item.children == nil ? "doc" : "folder.fill")
                    .lineLimit(1).truncationMode(.middle).help(item.id)
            }.listStyle(.bordered(alternatesRowBackgrounds: true))
        }
    }

    @ViewBuilder private func warningRow(_ warning: BearConversionPlan.WarningItem) -> some View {
        if warning.details.isEmpty {
            Label(warning.message, systemImage: "exclamationmark.triangle")
                .textSelection(.enabled)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Label(warning.message, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
                DisclosureGroup("Details") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(warning.details.indices, id: \.self) { index in
                            Text(warning.details[index])
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private func problemView(_ notice: BearProblemNotice) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Label(notice.message, systemImage: "exclamationmark.triangle")
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if canRevealStage, let stage = notice.stageLocation {
                    Button("Show in Finder") {
                        if let url = BearImport.verifiedStageURL(for: stage) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else {
                            canRevealStage = false
                        }
                    }
                    .controlSize(.small)
                }
                if !notice.details.isEmpty {
                    DisclosureGroup("Details", isExpanded: $showProblemDetails) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(notice.details.indices, id: \.self) { index in
                                Text(notice.details[index])
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 2)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: showProblemDetails ? 92 : 58)
    }

    private func setProblem(_ notice: BearProblemNotice?) {
        problem = notice
        showProblemDetails = false
        canRevealStage = notice?.stageLocation.flatMap(BearImport.verifiedStageURL(for:)) != nil
    }

    private func preview() {
        guard let source, let parent, task == nil else { return }
        setProblem(nil)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateDestination = trimmed.isEmpty ? nil : parent.appending(path: trimmed, directoryHint: .isDirectory)
        task = Task {
            defer { task = nil; stopping = false }
            do {
                let result = try await BearConversionPlan.prepare(source: source, parent: parent, name: name,
                                                                  archived: archived, trashed: trashed, libraries: store.libraries)
                try Task.checkCancellation()
                showWarnings = !result.warnings.isEmpty
                plan = result
            } catch {
                if !Task.isCancelled {
                    setProblem(BearConversionPlan.notice(for: error, destination: candidateDestination))
                }
            }
        }
    }

    private func commit(_ plan: BearConversionPlan) {
        guard task == nil else { return }
        setProblem(nil)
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
                setProblem(BearConversionPlan.notice(for: BearConversionPlan.Problem.registration(url, identity),
                                                     destination: plan.snapshot.destination))
            } catch is CancellationError {
                return
            } catch {
                if imported == nil {
                    setProblem(BearConversionPlan.notice(for: error, destination: plan.snapshot.destination))
                    self.plan = nil
                } else {
                    setProblem(BearProblemNotice(message: BearImportCopy.recordRetryProblem))
                }
            }
        }
    }
}
