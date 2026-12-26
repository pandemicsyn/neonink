import AppKit
import NeonInkCore
import SwiftUI

enum LinkImpactPresentation {
    static func primaryActionTitle(verb: String, impact: LinkImpact?, repairs: Set<Int>) -> String {
        guard let impact else { return "Check Links" }
        let updating = impact.rows.contains { repairs.contains($0.id) && $0.replacement != nil }
        return updating ? "\(verb) & Update" : verb
    }

    static func previewAnnouncement(for impact: LinkImpact) -> String {
        let affectedCount = impact.rows.filter { $0.kind != .unchanged }.count
        let base = switch affectedCount {
        case 0: "Link preview ready. No changes found in the links we checked."
        case 1: "Link preview ready. 1 link would change."
        default: "Link preview ready. \(affectedCount) links would change."
        }
        guard !impact.skippedItems.isEmpty else { return base }
        let skippedPhrase = impact.skippedItems.count == 1
            ? "1 file couldn’t be checked"
            : "\(impact.skippedItems.count) files couldn’t be checked"
        return "\(base) \(skippedPhrase), so automatic updates are off."
    }

    static func emptyMessage(for impact: LinkImpact) -> String {
        if impact.skippedItems.isEmpty {
            return switch impact.checkedDocumentCount {
            case 0: "No link changes found."
            case 1: "No link changes found in the file we checked."
            default: "No link changes found in the \(impact.checkedDocumentCount) files we checked."
            }
        }
        return switch impact.checkedDocumentCount {
        case 0: "No files could be checked."
        case 1: "No link changes found in the one file we could check."
        default: "No link changes found in the \(impact.checkedDocumentCount) files we could check."
        }
    }

    static func incompleteSummary(for impact: LinkImpact, rename: Bool) -> String? {
        guard !impact.skippedItems.isEmpty else { return nil }
        let files = impact.skippedItems.count == 1 ? "1 file" : "\(impact.skippedItems.count) files"
        let action = rename ? "rename" : "move"
        return "We couldn’t check \(files). You can still \(action) this item, but you’ll need to update links yourself."
    }

    static func skippedReasonText(_ reason: LinkImpact.SkippedItem.Reason) -> String {
        switch reason {
        case .notDownloaded: "Not downloaded from iCloud"
        case .tooLarge: "Too large to check"
        case .unreadable: "Couldn’t read file"
        case .unavailable: "Unavailable on this Mac"
        }
    }

    static func sectionHeader(for kind: LinkImpact.Kind, count: Int) -> String {
        switch kind {
        case .broken:
            count == 1
                ? "Without an update, 1 link would stop working"
                : "Without updates, \(count) links would stop working"
        case .changed:
            count == 1
                ? "1 link would change"
                : "\(count) links would change"
        case .unchanged:
            count == 1
                ? "1 link would still work"
                : "\(count) links would still work"
        }
    }

    static func rowStatus(for row: LinkImpact.Row, rename: Bool) -> String {
        let actionNoun = rename ? "rename" : "move"
        let gerund = rename ? "renaming" : "moving"
        switch row.kind {
        case .broken:
            if row.before.isEmpty {
                return "This link is already broken and still won’t open."
            }
            if row.replacement != nil {
                return "Without an update, this link won’t open."
            }
            let link = row.link.hasPrefix("[[") || row.link.hasPrefix("![[") ? row.link : "This link"
            return "\(link) won’t open after the \(actionNoun). You’ll need to update this link yourself."
        case .changed:
            if row.before.isEmpty {
                if row.after.count == 1 {
                    return "This link is currently broken. After \(gerund), it would open \(row.after[0])."
                }
                return "This link is currently broken. After \(gerund), it would match \(row.after.count) files."
            }
            if row.before.count == 1, row.after.count == 1 {
                let isNote = DocumentFormat.from(fileExtension: (row.after[0] as NSString).pathExtension) == .markdown
                return "This link would open a different \(isNote ? "note" : "file")."
            }
            if row.after.count > 1 {
                if row.before.count == 1 {
                    return "This link would match \(row.after.count) possible files instead of one."
                }
                return "This link would match a different set of \(row.after.count) files."
            }
            return "This link currently matches \(row.before.count) files. After \(gerund), it would open only \(row.after[0])."
        case .unchanged:
            return "Would still open → \(row.after.joined(separator: " · "))"
        }
    }

    static func manualNote(for row: LinkImpact.Row) -> String? {
        guard row.kind == .changed, row.replacement == nil else { return nil }
        if row.before.isEmpty {
            return "Check whether you want this link to open that file."
        }
        return "You’ll need to update this link yourself."
    }

    static func beforeDetail(for row: LinkImpact.Row) -> String? {
        guard row.kind != .unchanged else { return nil }
        if row.before.isEmpty {
            return "Now → No matching file (already broken)"
        }
        return "Now → \(row.before.joined(separator: " · "))"
    }

    static func afterDetail(for row: LinkImpact.Row, rename: Bool) -> String? {
        guard row.kind == .changed else { return nil }
        let prefix = rename ? "After renaming" : "After moving"
        return "\(prefix) → \(row.after.joined(separator: " · "))"
    }

    static func targetDisplay(for row: LinkImpact.Row) -> String? {
        guard let replacement = row.replacement else { return nil }
        guard let resolved = row.targetPath else { return replacement }
        if let hash = replacement.firstIndex(of: "#") {
            return resolved + String(replacement[hash...])
        }
        return resolved
    }

    static func checkboxTitle(for row: LinkImpact.Row) -> String? {
        guard let target = targetDisplay(for: row) else { return nil }
        return "Update this link in \(row.source) to open \(target)"
    }

    static func checkboxHint(for row: LinkImpact.Row) -> String? {
        guard row.replacement != nil else { return nil }
        return "Edits the saved note. Choose Link Details to see the exact change."
    }

    static func selectionSummary(for impact: LinkImpact, repairs: Set<Int>) -> String? {
        let affectedCount = impact.rows.filter { $0.kind != .unchanged }.count
        let selectedRows = impact.rows.filter { repairs.contains($0.id) && $0.replacement != nil }
        if selectedRows.isEmpty {
            if impact.rows.contains(where: { $0.replacement != nil }) {
                return "No links selected. Updating links clears any approvals on the notes you change. Check your drafts too."
            }
            if affectedCount > 0, impact.skippedItems.isEmpty {
                return "Check these links and any drafts. We’ll leave them as they are."
            }
            return nil
        }
        let selectedCount = selectedRows.count
        let distinctNotes = Array(Set(selectedRows.map(\.source))).sorted()
        let linkPhrase = selectedCount == 1 ? "1 link" : "\(selectedCount) links"
        let updateSentence: String
        let approvalSentence: String
        if distinctNotes.count == 1 {
            updateSentence = "We’ll update \(linkPhrase) in \(distinctNotes[0])."
            approvalSentence = "This clears any approval on that note."
        } else if distinctNotes.count <= 3 {
            let joined = ListFormatter.localizedString(byJoining: distinctNotes)
            updateSentence = "We’ll update \(linkPhrase) in \(distinctNotes.count) notes (\(joined))."
            approvalSentence = "This clears any approval on those notes."
        } else {
            updateSentence = "We’ll update \(linkPhrase) in \(distinctNotes.count) notes (including \(distinctNotes[0]) and \(distinctNotes[1]))."
            approvalSentence = "This clears any approval on those notes."
        }
        let unselectedAffected = max(0, affectedCount - selectedCount)
        let manualSentence = switch unselectedAffected {
        case 0: "Check your drafts too."
        case 1: "Check the other link and your drafts."
        default: "Check the other \(unselectedAffected) links and your drafts."
        }
        return "\(updateSentence) \(approvalSentence) \(manualSentence)"
    }
}

@MainActor @Observable
final class MoveReview {
    let store: AppStore
    let library: LibraryRecord
    let source: DocumentID
    let directory: String
    let rename: Bool
    private let naming: DocumentID?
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
    var primaryActionTitle: String { LinkImpactPresentation.primaryActionTitle(verb: verb, impact: impact, repairs: repairs) }

    init(store: AppStore, library: LibraryRecord, source: DocumentID, directory: String, rename: Bool, naming: DocumentID? = nil) {
        self.naming = naming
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

    func invalidMessage(for reason: ItemOperationError.InvalidReason) -> String {
        let keepSuffix = !folder && !suffix.isEmpty ? " We’ll keep \(suffix)." : ""
        switch reason {
        case .emptyName:
            return (folder ? "Enter a folder name." : "Enter a file name.") + keepSuffix
        case .containsSlash:
            return "Leave out the slash." + keepSuffix
        case .leadingDot:
            return "Names can’t start with a period." + keepSuffix
        case .forbiddenCharacters:
            return "Remove colons, backslashes, or control characters from the name." + keepSuffix
        case .nameTooLong:
            return (folder ? "Use a shorter folder name." : "Use a shorter name.") + keepSuffix
        case .insideSelf(let folderName):
            return "Choose a folder outside “\(folderName)”."
        case .extensionChanged, .other:
            return "Try a different name or folder."
        }
    }

    func conflictMessage(path: String, isHistoryOnly: Bool) -> String {
        let destLocation = directory.isEmpty ? store.libraryLabel(for: library.id) : directory
        if isHistoryOnly {
            if path == destination {
                let name = (destination as NSString).lastPathComponent
                return "Earlier review or reading history in Neon Ink still uses “\(name)” in \(destLocation). Choose another name."
            }
            return "Earlier review or reading history in Neon Ink still uses “\(path)”. Choose another name."
        }
        if path == destination {
            let name = (destination as NSString).lastPathComponent
            return "“\(name)” is taken in \(destLocation). Choose another name."
        }
        return "“\(path)” is already taken. Choose another name."
    }

    func staleMessage(for path: String?, hadSelections: Bool) -> String {
        let change = path.map { "“\($0)” changed." } ?? "The library changed."
        let unchanged = rename ? "Nothing was renamed." : "Nothing moved."
        let nextStep = hadSelections ? "Check the links again and reselect any updates." : "Check the links again."
        return "\(change) \(unchanged) \(nextStep)"
    }

    private func validateDestinationName() -> String? {
        if stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return invalidMessage(for: .emptyName)
        }
        if stem.unicodeScalars.contains("/") {
            return invalidMessage(for: .containsSlash)
        }
        if stem.unicodeScalars.first == "." {
            return invalidMessage(for: .leadingDot)
        }
        if stem.unicodeScalars.contains(":") || stem.unicodeScalars.contains("\\") ||
            stem.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return invalidMessage(for: .forbiddenCharacters)
        }
        if (stem + suffix).utf8.count > 255 {
            return invalidMessage(for: .nameTooLong)
        }
        if destination == source.relativePath {
            let keepSuffix = !folder && !suffix.isEmpty ? " We’ll keep \(suffix)." : ""
            return (folder ? "Enter a different folder name." : "Enter a different name.") + keepSuffix
        }
        return nil
    }

    private func previewError(_ problem: Error) -> String {
        switch problem {
        case ItemOperationError.invalid(let reason):
            invalidMessage(for: reason)
        case ItemOperationError.occupied:
            conflictMessage(path: destination, isHistoryOnly: false)
        case let conflict as ItemHistoryConflict:
            conflictMessage(path: conflict.path, isHistoryOnly: !conflict.isExistingDocument)
        default:
            store.itemErrorPresentation(
                for: problem, command: rename ? .rename : .move, itemName: source.fileName,
                destinationFolder: directory.isEmpty ? store.libraryLabel(for: library.id) : directory
            ).informativeText
        }
    }

    func review() {
        guard !busy else { return }
        error = nil
        busy = true
        task = Task {
            defer { busy = false }
            do {
                if let validationError = validateDestinationName() {
                    self.error = validationError
                    return
                }
                let work = Task.detached(priority: .userInitiated) { [library, source, destination] in
                    try LibraryItemPlan(library: library, source: source.relativePath, action: .move, destination: destination)
                }
                let plan = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                guard plan.isFolder == folder else { throw ItemOperationError.changed }
                try await store.checkHistory(plan, naming: naming)
                try Task.checkCancellation()
                let scan = Task.detached(priority: .userInitiated) { try LinkImpact(plan: plan) }
                impact = try await withTaskCancellationHandler { try await scan.value } onCancel: { scan.cancel() }
            } catch {
                self.error = previewError(error)
            }
        }
    }

    private func invalidate(changedPath: String?) {
        error = staleMessage(for: changedPath, hadSelections: !repairs.isEmpty)
        impact = nil
        repairs.removeAll()
    }

    /// A late change can surface in the ready check, selected edits or locked
    /// validation. Only pre-move conflicts throw. A committed move reports any
    /// unfinished repairs in MoveResult instead of reopening the sheet.
    func reviewAndCommit(
        present: () async -> Bool,
        commit: (LinkImpact, Set<Int>) async throws -> LinkImpact.MoveResult
    ) async throws -> (impact: LinkImpact, repairs: Set<Int>, outcome: LinkImpact.MoveResult)? {
        while await present(), let impact {
            do {
                let outcome = try await commit(impact, repairs)
                return (impact, repairs, outcome)
            } catch let stale as LinkImpact.StalePreview {
                invalidate(changedPath: stale.path)
            } catch ItemOperationError.changed {
                invalidate(changedPath: nil)
            }
        }
        return nil
    }

    func confirm(_ finish: @escaping () -> Void) {
        guard let impact, !busy else { return }
        error = nil
        busy = true
        task = Task {
            defer { busy = false }
            do {
                let paths = Set(impact.selected(repairs).keys)
                let check = Task.detached(priority: .userInitiated) { try impact.preflightRepairs(paths) }
                try await withTaskCancellationHandler { try await check.value } onCancel: { check.cancel() }
                try await store.checkHistory(impact.plan, naming: repairs.isEmpty ? naming : nil)
                try await store.editorDraftStore.checkLinkRepairs(paths, in: library.id)
                try Task.checkCancellation()
                finish()
            } catch let stale as LinkImpact.StalePreview {
                invalidate(changedPath: stale.path)
            } catch {
                self.error = previewError(error)
            }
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
                LinkImpactList(impact: impact, rename: model.rename, repairs: $model.repairs).disabled(model.busy)
                    .onAppear {
                        previewFocus = true
                        AccessibilityNotification.Announcement(LinkImpactPresentation.previewAnnouncement(for: impact)).post()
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
                Button(model.primaryActionTitle) {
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
        .onAppear { if !model.rename, model.error == nil { model.review() } }
    }
}

/// Keep the exact Markdown available without making the reader decode a URL.
private struct LinkDetailsButton: View {
    let row: LinkImpact.Row
    @State private var showingDetails = false

    var body: some View {
        Button("Link Details") { showingDetails.toggle() }
            .buttonStyle(.link)
            .font(.callout)
            .accessibilityLabel("Link details in \(row.source)")
            .popover(isPresented: $showingDetails) {
                ViewThatFits(in: .vertical) {
                    details.fixedSize(horizontal: false, vertical: true)
                    ScrollView { details }
                }
                .frame(width: 310)
                .frame(maxHeight: 300)
                .padding(16)
            }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Current link").font(.headline)
            Text(verbatim: row.link).font(.callout.monospaced()).textSelection(.enabled)
            if let replacement = row.replacement {
                Text("Proposed link").font(.headline).padding(.top, 4)
                Text(verbatim: replacement).font(.callout.monospaced()).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LinkImpactList: View {
    private static let maximumListHeight: CGFloat = 420

    let impact: LinkImpact
    let rename: Bool
    @Binding var repairs: Set<Int>

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if impact.rows.isEmpty {
                Label(LinkImpactPresentation.emptyMessage(for: impact), systemImage: impact.skippedItems.isEmpty ? "link" : "exclamationmark.triangle")
            } else if impact.rows.count <= 3 {
                // Short lists can still overflow when a long path wraps.
                ViewThatFits(in: .vertical) {
                    VStack(alignment: .leading, spacing: 10) { groups }
                        .fixedSize(horizontal: false, vertical: true)
                    scrollingGroups
                }.frame(maxHeight: Self.maximumListHeight)
            } else {
                scrollingGroups
            }
            if let incomplete = LinkImpactPresentation.incompleteSummary(for: impact, rename: rename) {
                VStack(alignment: .leading, spacing: 6) {
                    Label(incomplete, systemImage: "exclamationmark.triangle")
                    if !impact.skippedItems.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(impact.skippedItems) { item in
                                    Text("\(item.path) — \(LinkImpactPresentation.skippedReasonText(item.reason))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(height: min(96, CGFloat(impact.skippedItems.count) * 20))
                    }
                }
            }
            if let summary = LinkImpactPresentation.selectionSummary(for: impact, repairs: repairs) {
                Text(summary)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var scrollingGroups: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) { groups }
                .padding(.trailing, 8)
        }.frame(height: Self.maximumListHeight)
    }

    private var groups: some View {
        ForEach(LinkImpact.Kind.allCases, id: \.self) { kind in
            let rows = impact.rows.filter { $0.kind == kind }
            if !rows.isEmpty {
                Label {
                    Text(LinkImpactPresentation.sectionHeader(for: kind, count: rows.count))
                } icon: {
                    Image(systemName: symbol(kind))
                        .foregroundStyle(kind == .broken ? Color.orange : kind == .changed ? .blue : .green)
                }.font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(rows) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(row.source).fontWeight(.medium)
                            Spacer()
                            LinkDetailsButton(row: row)
                        }
                        Text(LinkImpactPresentation.rowStatus(for: row, rename: rename))
                        if let before = LinkImpactPresentation.beforeDetail(for: row) {
                            Text(before).font(.callout).foregroundStyle(.secondary)
                        }
                        if let after = LinkImpactPresentation.afterDetail(for: row, rename: rename) {
                            Text(after).font(.callout)
                        }
                        if let manualNote = LinkImpactPresentation.manualNote(for: row) {
                            Text(manualNote).font(.callout).foregroundStyle(.secondary)
                        }
                        if let title = LinkImpactPresentation.checkboxTitle(for: row) {
                            Toggle(title, isOn: Binding(get: { repairs.contains(row.id) }, set: {
                                if $0 { repairs.insert(row.id) } else { repairs.remove(row.id) }
                            })).toggleStyle(.checkbox).padding(.top, 2)
                                .accessibilityHint(LinkImpactPresentation.checkboxHint(for: row) ?? "")
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityElement(children: .contain)
                }
            }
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
    func previewMove(_ model: MoveReview, window: NSWindow, initialTitle: NewNoteTitle? = nil) async -> Bool {
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = model.verb
        let host = NSHostingView(rootView: LinkImpactSheet(model: model) { [weak window, weak panel] accepted in
            if let panel { window?.endSheet(panel, returnCode: accepted ? .OK : .cancel) }
        })
        host.sizingOptions = [.minSize, .maxSize, .intrinsicContentSize]
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        initialTitle?.linkReview = panel
        defer { initialTitle?.linkReview = nil }
        return await window.beginSheet(panel) == .OK
    }
}
