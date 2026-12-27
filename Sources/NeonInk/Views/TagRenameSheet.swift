import NeonInkCore
import SwiftUI

private struct TagDraftWarning: LocalizedError {
    var errorDescription: String? { "Check unsaved changes before renaming this tag. Nothing was saved." }
}

struct TagRenameResult {
    let notes: LinkImpact.MoveResult
    let collections: CollectionOutcome
    /// Every note this rename has saved, including in earlier tries.
    let updated: [String]
    /// The saved searches as they are now, so results describe real filters.
    let searches: [SavedSearch]
    var remaining: [String] { notes.remaining }
    var failureReasons: [String: String] { notes.failureReasons }

    enum CollectionOutcome {
        case none, updated, pendingNotes, conflict, saveFailed

        var needsRetry: Bool { self == .conflict || self == .saveFailed }
        func message(savedNotes: Bool) -> String? {
            let kept = savedNotes ? " Saved notes keep their changes." : ""
            return switch self {
            case .none, .updated: nil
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
        if !plan.rows.isEmpty { try checkReady(library, skipping: plan.leftAlone) }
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
            return tagRenameResult(preview, notes: notes)
        }
        let skipped = preview.leftAlone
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
        return tagRenameResult(preview, notes: result)
    }

    private func tagRenameResult(_ preview: TagRenamePreview, notes: LinkImpact.MoveResult) -> TagRenameResult {
        let outcome = updateTagCollections(preview, notes: notes)
        return TagRenameResult(notes: notes, collections: outcome,
                               updated: preview.rewritten(notes).keys.map(\.relativePath).sorted(), searches: savedSearches)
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

/// Takes the height its content needs, up to a limit. Gives up room in a short window.
private struct FittingHeight: Layout {
    var least: CGFloat
    var most: CGFloat
    /// Measuring a long lazy list would build every row.
    var fills = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = proposal.width ?? 540
        let natural = fills ? most : subviews.map { $0.sizeThatFits(.init(width: width, height: nil)).height }.max() ?? 0
        let ideal = min(natural.rounded(.up), most)
        return CGSize(width: width, height: proposal.height.map { min(ideal, max(least, $0)) } ?? ideal)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: .init(bounds.size)) }
    }
}

/// This sheet opens over the tag browser, where the Navigate menu can't reach it.
/// The buttons own the shortcuts and give them up while the full comparison is open.
struct TagEditStepper: View {
    let position: Int
    let count: Int
    let usesShortcuts: Bool
    let move: (Int) -> Void

    var body: some View {
        Button("Previous Edit", systemImage: "chevron.up") { move(-1) }
            .labelStyle(.iconOnly).help("Previous Edit (⌥⌘[)")
            .keyboardShortcut(usesShortcuts ? KeyboardShortcut("[", modifiers: [.option, .command]) : nil)
        Text("\(position + 1) of \(count)").monospacedDigit().fixedSize().accessibilityLabel("Edit \(position + 1) of \(count)")
        Button("Next Edit", systemImage: "chevron.down") { move(1) }
            .labelStyle(.iconOnly).help("Next Edit (⌥⌘])")
            .keyboardShortcut(usesShortcuts ? KeyboardShortcut("]", modifiers: [.option, .command]) : nil)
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
    @State var result: TagRenameResult?
    @State private var task: Task<Void, Never>?
    @State private var retry: TagRenamePreview.Retry?
    @State private var applying = false
    @State private var step: Step?
    @State private var comparison: FullNote?
    @State private var comparing: Task<Void, Never>?
    @FocusState private var notesFocused: Bool

    private struct Step {
        let note: String
        let cursor: ChangeCursor
    }

    private struct FullNote: Identifiable {
        let id: String
        let before: String
        let after: String
    }

    private var rename: TagRename? { TagRename(from: tag, to: name) }
    private var library: LibraryRecord? {
        guard let scope, !store.offlineLibraryIDs.contains(scope) else { return nil }
        return store.library(for: scope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let preview {
                let words = TagRenamePresentation(plan: preview, tag: tag, result: result)
                header(preview, words)
                if let error { failure(error) }
                if result == nil { changes(preview, words) } else { receipt(preview, words) }
            } else {
                Text("Rename Tag").font(.headline)
                Text("#" + tag).lineLimit(2).help(tag)
                form
                if let error { failure(error) }
                if task != nil { ProgressView("Checking notes…") }
            }
            Divider()
            buttons
        }
        .padding(20).frame(width: 580)
        .onChange(of: scope) { retry = nil }
        .onChange(of: name) { retry = nil }
        .interactiveDismissDisabled(applying)
        .onDisappear {
            comparing?.cancel()
            if !applying { task?.cancel() }
        }
        .sheet(item: $comparison) { note in
            DocumentChangesView(title: "Compare Full Note", relativePath: note.id, priorText: note.before, currentText: note.after,
                                priorLabel: "Before", currentLabel: "After", themeSnapshot: store.activeThemeSnapshot,
                                onClose: { comparison = nil })
                .frame(minWidth: 760, idealWidth: 920, minHeight: 540, idealHeight: 680)
                .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
    }

    /// Rename and Merge have no key of their own. Someone has to reach them and press Space.
    private var buttons: some View {
        HStack {
            if applying {
                ProgressView().controlSize(.small)
                Text("Saving changes…")
            } else {
                if let preview, result == nil {
                    // Without a notes list, focus starts here. Tab goes nowhere when nothing has focus.
                    KeyboardActionButton(title: "Back", takesFocus: preview.rows.isEmpty && error == nil) {
                        comparing?.cancel()
                        self.preview = nil
                        error = nil
                        retry = nil
                    }.fixedSize()
                }
                Spacer()
                // The button that started the changes is gone by now, so focus continues here.
                KeyboardActionButton(title: result == nil ? "Cancel" : "Done", key: .escape, takesFocus: result != nil || error != nil) {
                    task?.cancel()
                    dismiss()
                }.fixedSize()
                if let preview, result == nil, error == nil, !TagRenamePresentation(plan: preview, tag: tag).changesNothing {
                    KeyboardActionButton(title: preview.rows.isEmpty ? "Update Collections" : (preview.merge ? "Merge Tags" : "Rename Tag")) { apply(preview) }
                        .fixedSize().disabled(library == nil)
                } else if preview == nil {
                    // Return in the name field only reaches a SwiftUI default button.
                    Button("Preview Changes") { review() }
                        .keyboardShortcut(.defaultAction).disabled(library == nil || rename == nil || task != nil)
                } else if result == nil {
                    KeyboardActionButton(title: "Preview Again", key: .return) { review() }
                        .fixedSize().disabled(library == nil || rename == nil || task != nil)
                } else if result?.collections.needsRetry == true {
                    KeyboardActionButton(title: "Preview Collections") { review() }.fixedSize().disabled(library == nil)
                } else if result?.remaining.isEmpty == false || preview?.unfinished.isEmpty == false {
                    KeyboardActionButton(title: "Preview Remaining") { review() }.fixedSize().disabled(library == nil)
                }
            }
        }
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
        TextField("New tag name", text: $name)
            .background(NameFieldFocus().accessibilityHidden(true))
            .disabled(task != nil)
        if !name.isEmpty, rename == nil { Text("Use letters, numbers, hyphens or underscores. Separate nested tags with a slash.").fixedSize(horizontal: false, vertical: true) }
    }

    private func failure(_ message: String) -> some View {
        Text(message).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Header

    /// Both names, the library and the counts stay put while the lists scroll.
    private func header(_ plan: TagRenamePreview, _ words: TagRenamePresentation) -> some View {
        let library = store.library(for: plan.library.id) == nil ? "Unavailable Library" : store.libraryLabel(for: plan.library.id)
        let new = plan.rename.new
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if words.finished {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
                }
                Text(verbatim: words.title).font(.headline).lineLimit(2).truncationMode(.middle)
                    .help(Text(verbatim: words.title)).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
                Label(library, systemImage: "folder").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    .frame(maxWidth: 220, alignment: .trailing)
                    .help(library).accessibilityLabel("Library: \(library)")
            }
            if !words.finished {
                Text(verbatim: "#\(tag) → #\(new)").font(.title3.bold()).lineLimit(2).truncationMode(.middle)
                    .help(Text(verbatim: "#\(tag) → #\(new)"))
                    .accessibilityLabel(Text(verbatim: plan.merge ? "Merge #\(tag) into #\(new)" : "Rename #\(tag) to #\(new)"))
            }
            HStack(spacing: 6) {
                if !words.summary.isEmpty { Text(words.summary).foregroundStyle(.secondary) }
                Spacer(minLength: 12)
                if let problems = words.problemSummary {
                    Label(problems, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    /// Warnings keep their full height. In a short window the lists shrink.
    private func message(_ text: String, warning: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true) }
            Text(text)
        }.fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Preview

    @ViewBuilder private func changes(_ plan: TagRenamePreview, _ words: TagRenamePresentation) -> some View {
        if let warning = words.warning { message(warning, warning: plan.merge && !plan.rows.isEmpty) }
        if !plan.rows.isEmpty {
            notes(plan)
            if let row = plan.rows.first(where: { $0.id == selected }) ?? plan.rows.first { edits(row, in: plan) }
        }
        if !plan.unfinished.isEmpty {
            message("Some remaining notes couldn’t be checked. Collections will stay unchanged.")
        } else if plan.uncheckedNotes, plan.collections.contains(where: { $0.change != nil }) {
            message("Skipped notes with the old tag may drop out of updated collections.")
        }
        if !plan.collections.isEmpty || !words.problems.isEmpty || !plan.excluded.isEmpty {
            sections(least: 56, most: plan.rows.isEmpty ? 280 : 150, count: plan.collections.count + words.problems.count) {
                collections(plan, words)
                problems(words)
                exclusions(plan, words)
            }
        }
    }

    @ViewBuilder private func notes(_ plan: TagRenamePreview) -> some View {
        let hidden = plan.rows.reduce(0) { $0 + $1.hiddenCount }
        HStack {
            sectionTitle("Notes to Update")
            Spacer()
            if hidden > 0 {
                Text(hidden == 1 ? "Read hides 1 of these edits" : "Read hides \(hidden.formatted()) of these edits").foregroundStyle(.orange)
            } else if plan.rows.count > 1 {
                Text("Select a note to see its edits").foregroundStyle(.secondary)
            }
        }
        let height = CGFloat(min(plan.rows.count, 5)) * 28 + 12
        List(selection: $selected) {
            ForEach(plan.rows) { row in
                HStack(spacing: 10) {
                    Text(row.id).lineLimit(1).truncationMode(.middle).help(row.id)
                    Spacer(minLength: 8)
                    if let hidden = TagRenamePresentation.hiddenTitle(row.hiddenCount) {
                        Text(hidden).foregroundStyle(row.id == selected ? AnyShapeStyle(.primary) : AnyShapeStyle(.orange)).fixedSize()
                    }
                    Text(TagRenamePresentation.editTitle(row)).foregroundStyle(.secondary).fixedSize()
                }.frame(height: 20).tag(row.id)
            }
        }
        .listStyle(.bordered)
        .environment(\.defaultMinListRowHeight, 28)
        .focused($notesFocused)
        .modifier(TabLeavesList())
        .accessibilityLabel("Notes to update")
        .onAppear { notesFocused = true }
        .frame(minHeight: min(height, 64), idealHeight: height, maxHeight: height)
    }

    @ViewBuilder private func edits(_ row: TagRenamePreview.Row, in plan: TagRenamePreview) -> some View {
        let count = row.edits.count
        let position = (step?.note == row.id ? step?.cursor : nil)?.clamped(to: count) ?? 0
        HStack(spacing: 8) {
            Text(row.id).bold().lineLimit(1).truncationMode(.middle).help(row.id).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if count > 1 {
                TagEditStepper(position: position, count: count, usesShortcuts: comparison == nil) { move($0, in: row) }
            }
            KeyboardActionButton(title: "Compare Full Note") { compare(row, in: plan) }.fixedSize().disabled(applying)
        }
        .controlSize(.small)
        if row.edits.indices.contains(position) {
            FittingHeight(least: 56, most: 150) {
                ScrollView { pair(row.edits[position], of: row) }
            }.background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private func pair(_ edit: TagRename.LinePair, of row: TagRenamePreview.Row) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if edit.hidden { Text(verbatim: "Inside %% comments %%. Read hides this text.").foregroundStyle(.orange) }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    Text("Before").foregroundStyle(.secondary)
                    line(edit.before, color: .red)
                }
                GridRow {
                    Text("After").foregroundStyle(.secondary)
                    if let after = edit.after {
                        line(after, color: .green)
                    } else {
                        Text("Line removed. The new tag is already in this list.").frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if row.edits.count < row.count {
                Text("Showing \(row.edits.count) of \(row.count.formatted()) edits. Compare the full note to check the rest.").foregroundStyle(.secondary)
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ side: TagRename.LinePair.Side, color: Color) -> some View {
        var changed = AttributedString(side.changed)
        changed.backgroundColor = color.opacity(0.25)
        changed.inlinePresentationIntent = .stronglyEmphasized
        return Text(AttributedString(side.lead) + changed + AttributedString(side.trail))
            .font(.body.monospaced()).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func move(_ offset: Int, in row: TagRenamePreview.Row) {
        let current = step?.note == row.id ? step?.cursor : nil
        let index = (current ?? ChangeCursor()).stepping(offset, count: row.edits.count)
        step = Step(note: row.id, cursor: ChangeCursor(index: index))
        let edit = row.edits[index]
        let after = edit.after.map { "After: \($0.text)" } ?? "Line removed"
        let place = edit.hidden ? "Inside a comment that Read hides. " : ""
        AccessibilityNotification.Announcement("Edit \(index + 1) of \(row.edits.count). \(place)Before: \(edit.before.text). \(after)").post()
    }

    // MARK: - Shared sections

    /// Lazy stacks misreport their height until every row is built, so only long
    /// lists use one. Those fill the space anyway.
    private func sections(least: CGFloat, most: CGFloat, count: Int, @ViewBuilder content: () -> some View) -> some View {
        let long = count > 20
        let rows = content()
        return FittingHeight(least: least, most: most, fills: long) {
            ScrollView {
                Group {
                    if long {
                        LazyVStack(alignment: .leading, spacing: 8) { rows }
                    } else {
                        VStack(alignment: .leading, spacing: 8) { rows }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.subheadline.bold()).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func collections(_ plan: TagRenamePreview, _ words: TagRenamePresentation) -> some View {
        if !plan.collections.isEmpty {
            sectionTitle("Collections")
            ForEach(plan.collections) { row in
                let item = words.collection(row)
                VStack(alignment: .leading, spacing: 3) {
                    if item.state == .updated, let previous = item.previous {
                        DisclosureGroup {
                            Text(verbatim: "Before: \(previous)").foregroundStyle(.secondary).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        } label: { collectionTitle(item, words) }
                    } else {
                        collectionTitle(item, words)
                    }
                    if let detail = item.detail { Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                    if row.contradiction, item.state == .changes || item.state == .updated {
                        Text("The new filters can’t match any notes.").foregroundStyle(.orange)
                    }
                }
            }
        }
    }

    private func collectionTitle(_ item: TagRenamePresentation.Collection, _ words: TagRenamePresentation) -> some View {
        let scope = words.scopeTitle(item.scope) { store.library(for: $0) == nil ? nil : store.libraryLabel(for: $0) }
        let name = HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(item.name).bold().lineLimit(1).truncationMode(.middle).help(item.name)
            Text(scope).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(scope)
        }
        let previous = item.state == .changes ? item.previous : nil
        let rule = Text(verbatim: previous.map { "\($0) → \(item.rule)" } ?? item.rule)
            .accessibilityLabel(Text(verbatim: previous.map { "Changes from \($0) to \(item.rule)" } ?? item.rule))
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                name
                Spacer(minLength: 0)
                rule.fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                name
                rule.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func problems(_ words: TagRenamePresentation) -> some View {
        let problems = words.problems
        if !problems.isEmpty {
            sectionTitle("Needs Attention")
            ForEach(problems) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.id).lineLimit(1).truncationMode(.middle).help(item.id)
                    Text(item.reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.accessibilityElement(children: .combine)
            }
        }
        if let followUp = words.followUp { Text(followUp).fixedSize(horizontal: false, vertical: true) }
    }

    @ViewBuilder private func exclusions(_ plan: TagRenamePreview, _ words: TagRenamePresentation) -> some View {
        if !plan.excluded.isEmpty {
            let limit = 50
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.excluded.prefix(limit)) { item in
                        Text(verbatim: "\(item.id): \(TagRenamePresentation.reason(for: item))").fixedSize(horizontal: false, vertical: true)
                    }
                    if plan.excluded.count > limit { Text("And \((plan.excluded.count - limit).formatted()) more.") }
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                Text(words.exclusionTitle).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    // MARK: - Results

    @ViewBuilder private func receipt(_ plan: TagRenamePreview, _ words: TagRenamePresentation) -> some View {
        let updated = result?.updated ?? []
        if let text = result?.collections.message(savedNotes: !updated.isEmpty) { message(text, warning: true) }
        if !plan.collections.isEmpty || !words.problems.isEmpty || !plan.excluded.isEmpty || !updated.isEmpty || words.followUp != nil {
            sections(least: 90, most: 340, count: plan.collections.count + words.problems.count + updated.count) {
                problems(words)
                collections(plan, words)
                if !updated.isEmpty {
                    sectionTitle("Updated Notes")
                    ForEach(updated, id: \.self) { path in
                        Label {
                            Text(path).lineLimit(1).truncationMode(.middle).help(path)
                        } icon: {
                            Image(systemName: "checkmark").foregroundStyle(.green).accessibilityHidden(true)
                        }
                    }
                }
                exclusions(plan, words)
            }
        }
    }

    // MARK: - Actions

    private func review() {
        guard let library, let rename else { return }
        if let result, let preview { retry = preview.retry(result.notes) }
        comparing?.cancel()
        error = nil
        preview = nil
        result = nil
        step = nil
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

    private func compare(_ row: TagRenamePreview.Row, in plan: TagRenamePreview) {
        // Saving replaces the version this reads.
        guard !applying else { return }
        comparing?.cancel()
        comparing = Task {
            do {
                let note = try await Task.detached(priority: .userInitiated) { try plan.fullNote(row.id) }.value
                try Task.checkCancellation()
                comparison = FullNote(id: row.id, before: note.before, after: note.after)
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func apply(_ plan: TagRenamePreview) {
        comparing?.cancel()
        comparison = nil
        applying = true
        task = Task {
            defer { applying = false; task = nil }
            do {
                let saved = try await store.applyTagRename(plan)
                result = saved
                let words = TagRenamePresentation(plan: plan, tag: tag, result: saved)
                AccessibilityNotification.Announcement([words.title, words.summary, words.problemSummary ?? ""].filter { !$0.isEmpty }.joined(separator: ". ")).post()
            } catch { self.error = error.localizedDescription }
        }
    }
}

/// A SwiftUI list keeps Tab to itself, so the controls after it can’t be reached from the keyboard.
private struct TabLeavesList: ViewModifier {
    @State private var place = NSView()

    func body(content: Content) -> some View {
        content
            .background(Place(view: place).accessibilityHidden(true))
            // Shift-Tab arrives as a backtab character.
            .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")]) { press in
                guard press.modifiers.isDisjoint(with: [.command, .control, .option]), let window = place.window else { return .ignored }
                window.moveKeyFocus(back: press.modifiers.contains(.shift))
                return .handled
            }
    }

    private struct Place: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_: NSView, context: Context) {}
    }
}

/// Starts the form in the name field. When Back leaves the window, AppKit can hand its focus to Cancel, and
/// SwiftUI then drops a FocusState request made in the same update.
private struct NameFieldFocus: NSViewRepresentable {
    func makeNSView(context: Context) -> NameFieldFocusView { NameFieldFocusView() }
    func updateNSView(_ view: NameFieldFocusView, context: Context) { view.isEnabled = context.environment.isEnabled }
}

private final class NameFieldFocusView: NSView {
    /// The field can’t keep focus while notes are checked. Restore it afterwards unless something else has focus.
    var isEnabled = true {
        didSet { if isEnabled, !oldValue { focusName(onlyIfUnfocused: true) } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { focusName(onlyIfUnfocused: false) }
    }

    private func focusName(onlyIfUnfocused: Bool) {
        // Wait for SwiftUI to finish this update.
        Task {
            guard isEnabled, let window, let content = window.contentView, let field = Self.field(in: content) else { return }
            if field.currentEditor() != nil { return }
            if onlyIfUnfocused, window.firstResponder !== window, window.firstResponder !== content { return }
            window.makeFirstResponder(field)
        }
    }

    /// The sheet has one text field to type in.
    private static func field(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }
}
