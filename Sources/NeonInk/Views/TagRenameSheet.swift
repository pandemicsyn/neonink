import NeonInkCore
import SwiftUI

private struct TagDraftWarning: LocalizedError {
    var errorDescription: String? { "Check unsaved changes before renaming this tag. Nothing was saved." }
}

struct TagRenameResult {
    let notes: LinkImpact.MoveResult
    let collections: CollectionOutcome
    var remaining: [String] { notes.remaining }
    var failureReasons: [String: String] { notes.failureReasons }

    enum CollectionOutcome {
        case none, updated, pendingNotes, conflict, saveFailed

        var needsRetry: Bool { self == .conflict || self == .saveFailed }
        func message(savedNotes: Bool) -> String? {
            let kept = savedNotes ? " Saved notes keep their changes." : ""
            return switch self {
            case .none: nil
            case .updated: "Saved the collection changes."
            case .pendingNotes: "Collections stayed unchanged. Finish updating the remaining notes first."
            case .conflict: "Something changed after the preview, so no collections were updated." + kept
            case .saveFailed: "Couldn’t save the collection changes. No collections were updated." + kept
            }
        }
    }
}

extension AppStore {
    func previewTagRename(_ rename: TagRename, in library: LibraryRecord, retry: TagRenamePreview.Retry? = nil) async throws -> TagRenamePreview {
        let state = persistence.fileURL
        var skipped = Set<String>()
        if case .activeUnsavedEdits(let note) = libraryRemovalBlocker(for: library.id) {
            skipped.insert(note.relativePath)
        }
        guard self.library(for: library.id)?.rootIdentity == library.rootIdentity, !offlineLibraryIDs.contains(library.id) else {
            throw ItemOperationError.changed
        }
        let blocked = skipped
        let searches = savedSearches
        let onlyLibrary = libraries.count == 1 && offlineLibraryIDs.isEmpty
        let task = Task.detached(priority: .userInitiated) {
            try TagRenamePreview(library: library, rename: rename, stateURL: state, blocked: blocked, retry: retry, searches: searches, onlyLibrary: onlyLibrary)
        }
        let plan = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        if !plan.rows.isEmpty { try checkReady(library, skipping: blocked.union(plan.skipped.keys)) }
        return plan
    }

    func applyTagRename(_ preview: TagRenamePreview, beforeWrite: @escaping @Sendable (String) throws -> Void = { _ in }) async throws -> TagRenameResult {
        guard !organizingItem, creation == nil, pendingMove == nil else { throw ItemOperationError.changed }
        organizingItem = true
        defer { organizingItem = false }
        let state = persistence.fileURL
        if preview.rows.isEmpty {
            // Collection-only retries have no editor writes to coordinate. Still
            // revalidate the inventory before changing an All Libraries filter.
            let notes = try await Task.detached(priority: .userInitiated) {
                try preview.apply(stateURL: state, openNote: nil)
            }.value
            return TagRenameResult(notes: notes, collections: updateTagCollections(preview, notes: notes))
        }
        let skipped = preview.blocked.union(preview.skipped.keys)
        try checkReady(preview.library, skipping: skipped)
        saveImmediately()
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
                try preview.apply(stateURL: state, openNote: open, beforeWrite: beforeWrite)
            }.value
        }
        scanLibrary(id: id)
        let outcome = updateTagCollections(preview, notes: result)
        return TagRenameResult(notes: result, collections: outcome)
    }

    /// Keep the scope checks and compare-and-save in one main actor turn.
    private func updateTagCollections(_ preview: TagRenamePreview, notes: LinkImpact.MoveResult) -> TagRenameResult.CollectionOutcome {
        let changes = preview.collections.compactMap(\.change)
        guard !changes.isEmpty else { return .none }
        guard notes.remaining.isEmpty, preview.unfinished.isEmpty else { return .pendingNotes }
        let current = Dictionary(uniqueKeysWithValues: savedSearches.map { ($0.id, $0) })
        guard let liveLibrary = library(for: preview.library.id), liveLibrary.rootIdentity == preview.library.rootIdentity,
              liveLibrary.rootPath == preview.library.rootPath, liveLibrary.exclusions == preview.library.exclusions,
              !offlineLibraryIDs.contains(preview.library.id) else { return .conflict }
        // An All Libraries change needs every note checked. An edit since the
        // preview could still hold the old tag. This rename's own save and versions
        // the preview already checked can't, even while they wait for a scan.
        let own = notes.openNote?.write
        let editing = libraryRemovalBlocker(for: preview.library.id) != nil || pendingEditorSaves.contains { note, saved in
            note.libraryID == preview.library.id && !(note.relativePath == own?.path && saved.revision == own?.revision)
                && !preview.checked(note.relativePath, revision: saved.revision)
        }
        for row in preview.collections where row.change != nil {
            guard let live = current[row.id], live.scope == row.search.scope,
                  live.query.utf8.elementsEqual(row.search.query.utf8),
                  live.scope != .allLibraries || (libraries.count == 1 && offlineLibraryIDs.isEmpty && !editing) else { return .conflict }
        }
        do {
            try updateSavedSearchQueries(changes, replacing: preview.rewritten(notes))
            return .updated
        } catch is SavedSearchError {
            return .conflict
        } catch {
            return .saveFailed
        }
    }
}

struct TagRenameSheet: View {
    let store: AppStore
    let tag: String
    @State var scope: UUID?
    @Environment(\.dismiss) private var dismiss
    @State var name = ""
    @State var preview: TagRenamePreview?
    @State var selected: String?
    @State var error: String?
    @State private var result: TagRenameResult?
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
            if let preview {
                // The choices are locked in. Leave the room for warnings and notes.
                let library = store.library(for: preview.library.id) == nil ? "Unavailable Library" : store.libraryLabel(for: preview.library.id)
                let new = preview.rename.new
                Text(verbatim: "#\(tag) → #\(new) in \(library)").lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                    .help(Text(verbatim: "#\(tag) → #\(new) in \(library)"))
                    .accessibilityLabel(Text(verbatim: preview.merge ? "Merge #\(tag) into #\(new) in \(library)" : "Rename #\(tag) to #\(new) in \(library)"))
            } else {
                Text("#" + tag).lineLimit(2).help(tag)
                form
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            if let preview {
                details(preview)
            } else if task != nil {
                ProgressView("Checking notes…")
            }
            Divider()
            HStack {
                if applying {
                    ProgressView().controlSize(.small)
                    Text("Saving changes…")
                } else {
                    if preview != nil, result == nil {
                        Button("Back") { preview = nil; error = nil; retry = nil }
                    }
                    Spacer()
                    Button(result == nil ? "Cancel" : "Done") { task?.cancel(); dismiss() }
                        .keyboardShortcut(.cancelAction)
                    if let preview, result == nil, error == nil, !preview.rows.isEmpty || (preview.unfinished.isEmpty && preview.collections.contains { $0.change != nil }) {
                        Button(preview.rows.isEmpty ? "Update Collections" : (preview.merge ? "Merge Tags" : "Rename Tag")) { apply(preview) }.disabled(library == nil)
                    } else if result == nil {
                        Button(preview == nil ? "Preview Changes" : "Preview Again") { review() }
                            .keyboardShortcut(.defaultAction).disabled(library == nil || rename == nil || task != nil)
                    } else if result?.collections.needsRetry == true {
                        Button("Preview Collections") { review() }.disabled(library == nil)
                    } else if result?.remaining.isEmpty == false || preview?.unfinished.isEmpty == false {
                        Button("Preview Remaining") { review() }.disabled(library == nil)
                    }
                }
            }
        }
        .padding(20).frame(width: 580)
        .onChange(of: scope) { retry = nil }
        .onChange(of: name) { retry = nil }
        .interactiveDismissDisabled(applying)
        .onDisappear { if !applying { task?.cancel() } }
    }

    @ViewBuilder private var form: some View {
        Picker("Library", selection: $scope) {
            Text("Choose a Library").tag(UUID?.none)
            ForEach(store.libraries) { item in
                Text(store.libraryLabel(for: item.id)).tag(Optional(item.id))
                    .disabled(store.offlineLibraryIDs.contains(item.id))
            }
            if let scope, store.library(for: scope) == nil {
                Text("Unavailable Library").tag(Optional(scope))
            }
        }.disabled(task != nil)
        TextField("New tag name", text: $name).disabled(task != nil)
        if !name.isEmpty, rename == nil { Text("Use letters, numbers, hyphens or underscores. Separate nested tags with a slash.").fixedSize(horizontal: false, vertical: true) }
    }

    /// Warnings keep their full height. In a short window the lists below shrink.
    @ViewBuilder private func messages(_ plan: TagRenamePreview) -> some View {
        if let result {
            if !plan.rows.isEmpty { Text("Updated \(plan.rows.count - result.remaining.count) of \(plan.rows.count) notes.") }
            if let message = result.collections.message(savedNotes: plan.rows.count > result.remaining.count) { Text(message) }
        } else {
            if !plan.rows.isEmpty {
                Text("Nested tags change too. Updated notes lose their approval. There’s no automatic undo.")
                if plan.rows.contains(where: { $0.hidden.count > 0 }) {
                    Text(verbatim: "Read hides some of these changes in %% comments %%. Select a marked note to check them.")
                }
                if plan.merge { Text("These tags can’t be separated again automatically.").bold() }
            } else if !plan.collections.contains(where: { $0.change != nil }) || !plan.unfinished.isEmpty {
                Text("No notes or collections are ready to update.")
            } else {
                Text("Only collection filters will change. There’s no automatic undo.")
            }
            if !plan.unfinished.isEmpty {
                Text("Some remaining notes couldn’t be checked. Collections will stay unchanged.")
            } else if plan.incompleteCoverage && plan.collections.contains(where: { $0.change != nil }) {
                Text("Skipped notes with the old tag may drop out of updated collections.")
            }
        }
    }

    @ViewBuilder private func details(_ plan: TagRenamePreview) -> some View {
        Group { messages(plan) }.fixedSize(horizontal: false, vertical: true)
        let listHeight: CGFloat = plan.collections.isEmpty ? 155 : 205
        List(selection: $selected) {
            if !plan.collections.isEmpty {
                Section("Collections (\(plan.collections.count))") {
                    ForEach(plan.collections) { row in
                        DisclosureGroup {
                            Text(verbatim: "Before · " + row.search.query).textSelection(.enabled)
                            if let change = row.change {
                                Text(verbatim: (result?.collections == .updated ? "After · " : "Proposed · ") + change.newQuery).textSelection(.enabled)
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(row.search.name).bold()
                                if let reason = row.reason {
                                    Text(reason).foregroundStyle(.secondary)
                                } else if let result {
                                    Text(result.collections == .updated ? "Updated" : "Unchanged").foregroundStyle(.secondary)
                                }
                                if row.contradiction { Text("The new filters can’t match any notes.").foregroundStyle(.orange) }
                            }
                        }
                    }
                }
            }
            if !plan.rows.isEmpty {
                Section(result == nil ? "Notes to update (\(plan.rows.count))" : "Results") {
                    ForEach(plan.rows) { row in
                        HStack {
                            Text(row.id).help(row.id)
                            Spacer()
                            if let result {
                                Text(result.failureReasons[row.id] ?? "Updated")
                            } else {
                                VStack(alignment: .trailing) {
                                    Text(row.count == 1 ? "1 occurrence" : "\(row.count) occurrences")
                                    if row.hidden.count > 0 {
                                        Text("\(row.hidden.count) hidden in Read").foregroundStyle(.orange)
                                    }
                                }
                            }
                        }.tag(row.id)
                    }
                }
            }
            if !plan.skipped.isEmpty {
                Section("Skipped (\(plan.skipped.count))") {
                    ForEach(plan.skipped.keys.sorted(), id: \.self) { path in
                        Text(path + " — " + (plan.skipped[path] ?? "")).foregroundStyle(.secondary)
                    }
                }
            }
        }.frame(minHeight: 90, idealHeight: listHeight, maxHeight: listHeight)
        if result == nil, let row = plan.rows.first(where: { $0.id == selected }) {
            let paneHeight: CGFloat = row.hidden.count > 0 ? 165 : 115
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(row.hidden.passages.enumerated()), id: \.offset) { _, passage in
                        Text("Before · Hidden in Read").bold()
                        Text(verbatim: passage.before)
                        Text("After · Hidden in Read").bold()
                        Text(verbatim: passage.after)
                    }
                    if row.hidden.truncated {
                        Text("Only the first hidden changes are shown. Open the note in Source to check the rest.").foregroundStyle(.secondary)
                    }
                    if row.hidden.count < row.count {
                        Text("Before").bold()
                        Text(verbatim: row.before)
                        Text("After").bold()
                        Text(verbatim: row.after)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.frame(minHeight: 80, idealHeight: paneHeight, maxHeight: paneHeight)
        }
    }

    private func review() {
        guard let library, let rename else { return }
        if let result, let preview { retry = preview.retry(result.notes) }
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
