import AppKit
import NeonInkCore
import SwiftUI

@MainActor @Observable
final class MoveReview {
    let store: AppStore
    let library: LibraryRecord
    let source: DocumentID
    let directory: String
    let rename: Bool
    let folder: Bool
    let suffix: String
    var stem: String
    var impact: LinkImpact?
    var repairs = Set<Int>()
    var error: String?
    var busy = false
    var task: Task<Void, Never>?
    var verb: String { rename ? "Rename" : "Move" }
    var destination: String { (directory.isEmpty ? "" : directory + "/") + stem + suffix }

    init(store: AppStore, library: LibraryRecord, source: DocumentID, directory: String, rename: Bool) {
        self.store = store
        self.library = library
        self.source = source
        self.directory = directory
        self.rename = rename
        let folder = store.latestSnapshotsByLibrary[source.libraryID]?.documents[source] == nil
        self.folder = folder
        suffix = folder ? "" : "." + (source.fileName as NSString).pathExtension
        stem = folder ? source.fileName : (source.fileName as NSString).deletingPathExtension
    }

    func review() {
        guard !busy else { return }
        error = nil
        busy = true
        task = Task {
            defer { busy = false }
            do {
                guard !stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !stem.unicodeScalars.contains("/"),
                      destination != source.relativePath else { throw ItemOperationError.invalid }
                let work = Task.detached(priority: .userInitiated) { [library, source, destination] in
                    try LibraryItemPlan(library: library, source: source.relativePath, action: .move, destination: destination)
                }
                let plan = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                guard plan.isFolder == folder else { throw ItemOperationError.changed }
                try await store.checkHistory(plan)
                try Task.checkCancellation()
                let scan = Task.detached(priority: .userInitiated) { try LinkImpact(plan: plan) }
                impact = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
            } catch ItemOperationError.invalid {
                error = folder ? "Choose a different visible folder name without slashes." : "Choose a different visible name without slashes. The extension stays the same."
            } catch ItemOperationError.occupied {
                error = "An item or its history already uses this name. Choose another name."
            } catch { self.error = error.localizedDescription }
        }
    }

    func confirm(_ finish: @escaping () -> Void) {
        guard let impact, !busy else { return }
        error = nil
        busy = true
        task = Task {
            defer { busy = false }
            do {
                let check = Task.detached(priority: .userInitiated) { try impact.validate() }
                try await withTaskCancellationHandler { try await check.value } onCancel: { check.cancel() }
                try await store.checkHistory(impact.plan)
                try await store.editorDraftStore.checkLinkRepairs(Set(impact.selected(repairs).keys), in: library.id)
                try Task.checkCancellation()
                finish()
            } catch let stale as LinkImpact.StalePreview {
                self.impact = nil
                repairs.removeAll()
                error = stale.localizedDescription
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct LinkImpactSheet: View {
    @Bindable var model: MoveReview
    let finish: (Bool) -> Void
    @FocusState private var focused: Bool
    @State private var selection: TextSelection?
    @AccessibilityFocusState private var previewFocus: Bool

    private func selectName() {
        focused = true
        selection = TextSelection(range: model.stem.startIndex..<model.stem.endIndex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: model.folder ? "folder" : "doc.text")
                    .font(.largeTitle).foregroundStyle(.blue).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(model.verb) \(model.folder ? "folder" : "file")").font(.title2.bold())
                    Text(model.store.libraryLabel(for: model.library.id) + "  ›  " + model.source.relativePath)
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if let impact = model.impact {
                Label(model.destination, systemImage: "arrow.turn.down.right")
                    // Keep this a single accessibility element. A selectable
                    // label with an AX label override recurses through AppKit.
                    .font(.headline).accessibilityLabel("New path, " + model.destination)
                    .accessibilityFocused($previewFocus)
                LinkImpactList(impact: impact, repairs: $model.repairs).disabled(model.busy)
                    .onAppear {
                        previewFocus = true
                        let count = impact.rows.filter { $0.kind != .unchanged }.count
                        AccessibilityNotification.Announcement("Link preview ready. Changed links, \(count).").post()
                    }
            } else {
                HStack {
                    TextField(model.folder ? "Folder name" : "File name", text: $model.stem, selection: $selection)
                        .focused($focused).controlSize(.large)
                        .onChange(of: model.stem) { model.error = nil }
                        .onAppear {
                            selectName()
                        }
                    if !model.suffix.isEmpty { Text(model.suffix).font(.body.monospaced()).foregroundStyle(.secondary) }
                }.disabled(model.busy)
                Label(model.destination, systemImage: "arrow.turn.down.right").foregroundStyle(.secondary)
                    .accessibilityLabel("New path, " + model.destination)
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.primary)
                    .onAppear { AccessibilityNotification.Announcement(error).post() }
            }
            HStack {
                if model.busy {
                    ProgressView().controlSize(.small)
                    Text(model.impact == nil ? "Checking links…" : "Checking files…").foregroundStyle(.secondary)
                } else if model.impact != nil {
                    Button("Edit Name") {
                        model.impact = nil
                        model.repairs.removeAll()
                        model.error = nil
                    }
                }
                Spacer()
                Button("Cancel") { model.task?.cancel(); finish(false) }.keyboardShortcut(.cancelAction)
                Button(model.impact == nil ? "Continue" : model.verb) {
                    if model.impact == nil { model.review() }
                    else { model.confirm { finish(true) } }
                }.keyboardShortcut(.defaultAction)
                    .disabled(model.busy || model.destination == model.source.relativePath)
            }
        }
        .padding(22).frame(width: 560, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        .background(.background)
        .onChange(of: model.busy) {
            if !model.busy, model.impact == nil { selectName() }
        }
        .onAppear { if !model.rename { model.review() } }
    }
}

struct LinkImpactList: View {
    let impact: LinkImpact
    @Binding var repairs: Set<Int>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if impact.rows.isEmpty {
                Label("No changes found in checked links", systemImage: "link")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(LinkImpact.Kind.allCases, id: \.self) { kind in
                            let rows = impact.rows.filter { $0.kind == kind }
                            if !rows.isEmpty {
                                Label {
                                    Text(title(kind) + "  ·  \(rows.count)")
                                } icon: {
                                    Image(systemName: symbol(kind))
                                        .foregroundStyle(kind == .broken ? Color.orange : kind == .changed ? .blue : .green)
                                }.font(.headline).accessibilityAddTraits(.isHeader)
                                ForEach(rows) { row in
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(row.source).fontWeight(.medium)
                                        Text(row.link).font(.callout.monospaced()).textSelection(.enabled)
                                        if row.kind != .unchanged {
                                            Text("Before  ·  " + paths(row.before)).foregroundStyle(.secondary)
                                        }
                                        let outcome = row.kind == .unchanged ? "Still opens" : (row.replacement == nil ? "After" : "Without repair")
                                        Text(outcome + "  ·  " + paths(row.after))
                                        if let replacement = row.replacement {
                                            Toggle("Repair path to \(replacement)", isOn: Binding(get: { repairs.contains(row.id) }, set: {
                                                if $0 { repairs.insert(row.id) } else { repairs.remove(row.id) }
                                            })).toggleStyle(.checkbox).padding(.top, 2)
                                                .accessibilityHint("Updates " + row.source)
                                        }
                                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
                                        .accessibilityElement(children: .contain)
                                }
                            }
                        }
                    }.padding(.trailing, 8)
                }.frame(height: min(420, CGFloat(impact.rows.count) * 160))
            }
            if !impact.skipped.isEmpty {
                Label("Incomplete preview. Skipped \(impact.skipped.count) unavailable, large or unreadable items. Repairs are off.", systemImage: "exclamationmark.triangle")
            }
            if impact.rows.contains(where: { $0.replacement != nil }) {
                Text("Only checked repairs change saved notes. Repaired notes need fresh approval. Review other links and drafts manually.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if impact.rows.contains(where: { $0.kind != .unchanged }) {
                Text("Review these links and any drafts manually. No links will be edited.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func paths(_ paths: [String]) -> String { paths.isEmpty ? "No destination" : paths.joined(separator: "  ·  ") }
    private func title(_ kind: LinkImpact.Kind) -> String {
        switch kind {
        case .broken: "Broken links"
        case .changed: "Changed destinations"
        case .unchanged: "Unchanged links and aliases"
        }
    }

    private func symbol(_ kind: LinkImpact.Kind) -> String {
        switch kind {
        case .broken: "exclamationmark.triangle"
        case .changed: "arrow.triangle.branch"
        case .unchanged: "checkmark.circle"
        }
    }
}

extension AppStore {
    func previewMove(_ id: DocumentID, library: LibraryRecord, directory: String, rename: Bool, window: NSWindow) async -> (LinkImpact, Set<Int>)? {
        let model = MoveReview(store: self, library: library, source: id, directory: directory, rename: rename)
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = model.verb
        let host = NSHostingView(rootView: LinkImpactSheet(model: model) { [weak window, weak panel] accepted in
            if let panel { window?.endSheet(panel, returnCode: accepted ? .OK : .cancel) }
        })
        host.sizingOptions = [.minSize, .maxSize, .intrinsicContentSize]
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        guard await window.beginSheet(panel) == .OK, let impact = model.impact else { return nil }
        return (impact, model.repairs)
    }
}
