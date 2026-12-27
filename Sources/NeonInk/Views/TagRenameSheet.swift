import NeonInkCore
import SwiftUI

private struct TagDraftWarning: LocalizedError {
    var errorDescription: String? { "Check unsaved changes before renaming this tag. Nothing was saved." }
}

extension AppStore {
    func previewTagRename(_ rename: TagRename, in library: LibraryRecord, retry: TagRenamePreview.Retry? = nil) async throws -> TagRenamePreview {
        let state = persistence.fileURL
        var skipped = Set<String>()
        if case .activeUnsavedEdits(let note) = libraryRemovalBlocker(for: library.id) {
            skipped.insert(note.relativePath)
        }
        try checkReady(library, skipping: skipped)
        let blocked = skipped
        let task = Task.detached(priority: .userInitiated) {
            try TagRenamePreview(library: library, rename: rename, stateURL: state, blocked: blocked, retry: retry)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func applyTagRename(_ preview: TagRenamePreview) async throws -> LinkImpact.MoveResult {
        guard !organizingItem, creation == nil, pendingMove == nil else { throw ItemOperationError.changed }
        let skipped = preview.blocked.union(preview.skipped.keys)
        try checkReady(preview.library, skipping: skipped)
        organizingItem = true
        defer { organizingItem = false }
        saveImmediately()
        let state = persistence.fileURL
        let id = preview.library.id
        let result = try await commitReviewedWrites(in: id) { open in
            do {
                try await self.editorDraftStore.checkLinkRepairs(Set(preview.rows.map(\.id)), in: id)
            } catch {
                throw TagDraftWarning()
            }
            try self.checkReady(preview.library, skipping: skipped)
            // Once saving starts, finish every note even if the caller goes away.
            return try await Task.detached(priority: .userInitiated) {
                try preview.apply(stateURL: state, openNote: open)
            }.value
        }
        // M7 integration: after every note succeeds, call updateSavedSearchQueries(_:)
        // for this library only. List all-library searches as unchanged because
        // other libraries still use the old name. Ignore other library scopes.
        scanLibrary(id: id)
        return result
    }
}

struct TagRenameSheet: View {
    let store: AppStore
    let tag: String
    @State var scope: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var preview: TagRenamePreview?
    @State private var selected: String?
    @State private var error: String?
    @State private var result: LinkImpact.MoveResult?
    @State private var task: Task<Void, Never>?
    @State private var retry: TagRenamePreview.Retry?
    @State private var applying = false

    private var rename: TagRename? { TagRename(from: tag, to: name) }
    private var library: LibraryRecord? {
        guard let scope, !store.offlineLibraryIDs.contains(scope) else { return nil }
        return store.library(for: scope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(preview?.merge == true ? "Merge Tags" : "Rename Tag").font(.headline)
            Text("#" + tag).lineLimit(2).help(tag)
            Picker("Library", selection: $scope) {
                Text("Choose a Library").tag(UUID?.none)
                ForEach(store.libraries) { item in
                    Text(store.libraryLabel(for: item.id)).tag(Optional(item.id))
                        .disabled(store.offlineLibraryIDs.contains(item.id))
                }
                if let scope, store.library(for: scope) == nil {
                    Text("Unavailable Library").tag(Optional(scope))
                }
            }.disabled(task != nil || preview != nil)
            TextField("New tag name", text: $name).disabled(task != nil || preview != nil)
            if !name.isEmpty, rename == nil { Text("Use letters, numbers, hyphens or underscores. Separate nested tags with a slash.") }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let preview {
                details(preview)
            } else if task != nil {
                ProgressView("Checking notes…")
            }
            Divider()
            HStack {
                if applying {
                    ProgressView().controlSize(.small)
                    Text("Saving notes…")
                } else {
                    if preview != nil, result == nil {
                        Button("Back") { preview = nil; error = nil; retry = nil }
                    }
                    Spacer()
                    Button(result == nil ? "Cancel" : "Done") { task?.cancel(); dismiss() }
                        .keyboardShortcut(.cancelAction)
                    if let preview, result == nil, error == nil, !preview.rows.isEmpty {
                        Button(preview.merge ? "Merge Tags" : "Rename Tag") { apply(preview) }.disabled(library == nil)
                    } else if result == nil {
                        Button(preview == nil ? "Preview Changes" : "Preview Again") { review() }
                            .keyboardShortcut(.defaultAction).disabled(library == nil || rename == nil || task != nil)
                    } else if result?.remaining.isEmpty == false {
                        Button("Preview Remaining") { review() }.disabled(library == nil)
                    }
                }
            }
        }
        .padding(20).frame(width: 580)
        .interactiveDismissDisabled(applying)
        .onDisappear { if !applying { task?.cancel() } }
    }

    @ViewBuilder private func details(_ plan: TagRenamePreview) -> some View {
        if let result {
            Text("Updated \(plan.rows.count - result.remaining.count) of \(plan.rows.count) notes.")
        } else {
            Text("Nested tags change too. Each name changes once. Updating a note clears its approval. There’s no automatic undo.")
            if plan.merge { Text("These tags can’t be separated again automatically.").bold() }
            if plan.rows.isEmpty { Text("No notes are ready to update.") }
        }
        List(selection: $selected) {
            Section(result == nil ? "Notes to update (\(plan.rows.count))" : "Results") {
                ForEach(plan.rows) { row in
                    HStack {
                        Text(row.id).help(row.id)
                        Spacer()
                        if let result {
                            Text(result.failureReasons[row.id] ?? "Updated")
                        } else {
                            Text(row.count == 1 ? "1 occurrence" : "\(row.count) occurrences")
                        }
                    }.tag(row.id)
                }
            }
            if !plan.skipped.isEmpty {
                Section("Skipped (\(plan.skipped.count))") {
                    ForEach(plan.skipped.keys.sorted(), id: \.self) { path in
                        Text(path + " — " + (plan.skipped[path] ?? "")).foregroundStyle(.secondary)
                    }
                }
            }
        }.frame(height: 155)
        if result == nil, let row = plan.rows.first(where: { $0.id == selected }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Before").bold()
                    Text(verbatim: row.before)
                    Text("After").bold()
                    Text(verbatim: row.after)
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(height: 115)
        }
    }

    private func review() {
        guard let library, let rename else { return }
        if let result, let preview { retry = preview.retry(result) }
        error = nil
        preview = nil
        result = nil
        task = Task {
            defer { task = nil }
            do {
                let plan = try await store.previewTagRename(rename, in: library, retry: retry)
                try Task.checkCancellation()
                selected = plan.rows.first?.id
                preview = plan
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func apply(_ plan: TagRenamePreview) {
        applying = true
        task = Task {
            defer { applying = false; task = nil }
            do { result = try await store.applyTagRename(plan) }
            catch { self.error = error.localizedDescription }
        }
    }
}
