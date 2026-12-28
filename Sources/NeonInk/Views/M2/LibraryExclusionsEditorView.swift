import NeonInkCore
import SwiftUI

/// The preview and Add/Update use the same validated rule set. An incomplete edit
/// never removes the previous rule or lets Save silently drop what is in the field.
struct ExclusionRuleEditor {
    var draft: LibraryExclusionsDraft
    var input = "" {
        didSet {
            if !isEditing { singleRule = false }
        }
    }

    var editing: String?
    var singleRule = false

    var hasSeparators: Bool { input.rangeOfCharacter(from: CharacterSet(charactersIn: ",\n")) != nil }
    var hasInput: Bool { !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isEditing: Bool { hasInput || editing != nil }

    var proposal: Result<LibraryExclusionsDraft, LibraryExclusionValidationError> {
        guard isEditing else { return .success(draft) }
        var next = draft
        if let editing {
            if input == editing && (singleRule || !hasSeparators) { return .success(draft) }
            next.removePattern(editing)
        }
        if singleRule {
            if case .failure(let error) = next.addPattern(input) { return .failure(error) }
            return .success(next)
        }
        let outcome = next.addPatterns(fromBatchInput: input)
        if let error = outcome.errors.first { return .failure(error) }
        return .success(next)
    }

    mutating func edit(_ rule: String) {
        editing = rule
        input = rule
        singleRule = hasSeparators
    }

    mutating func clear() {
        editing = nil
        singleRule = false
        input = ""
    }

    mutating func apply() {
        guard case .success(let next) = proposal else { return }
        draft = next
        clear()
    }
}

struct LibraryExclusionsEditorView: View {
    let store: AppStore
    let library: LibraryRecord
    let onCancel: () -> Void

    @State private var rules: ExclusionRuleEditor
    @State private var showDefaults = false
    @State private var inventory: ExclusionInventory?
    @State private var result: (Query, ExclusionInventory.Impact)?
    @State private var failed: Query?
    @State private var retry = 0
    @State private var confirmBroaderScope = false
    @State private var saveError: String?
    @FocusState private var isInputFocused: Bool

    init(store: AppStore, library: LibraryRecord, onCancel: @escaping () -> Void) {
        self.store = store
        self.library = library
        self.onCancel = onCancel
        _rules = State(initialValue: ExclusionRuleEditor(draft: LibraryExclusionsDraft(patterns: library.exclusions)))
    }

    private struct Query: Equatable {
        let proposed: [String]
        let retry: Int
    }

    private var query: Query? {
        guard case .success(let proposal) = rules.proposal else { return nil }
        return Query(proposed: proposal.patterns, retry: retry)
    }

    private var impact: ExclusionInventory.Impact? {
        guard let result, result.0 == query else { return nil }
        return result.1
    }

    private var registrationUnchanged: Bool {
        guard let current = store.library(for: library.id) else { return false }
        return LibraryScopeID(current) == LibraryScopeID(library)
    }

    private var canSave: Bool {
        guard registrationUnchanged, !rules.isEditing, rules.draft.hasChanges(comparedTo: library.exclusions) else { return false }
        // A missing drive must not stop someone from adding restrictions.
        if failed == query { return Set(library.exclusions).isSubset(of: Set(rules.draft.patterns)) }
        return impact != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Label("Exclusions for \(library.displayName)", systemImage: "folder.badge.minus")
                    .font(.title3.bold()).lineLimit(2)
                Text("Paths start at \(library.rootPath)").font(.callout)
                    .foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }.padding(18)
            Divider()
            inputSection.padding(18)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    preview
                    patternList
                }
                .padding(.horizontal, 18).padding(.bottom, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(minWidth: 584, idealWidth: 640, minHeight: 508, idealHeight: 594)
        .task(id: query) { await updatePreview(query) }
        .onAppear { isInputFocused = true }
        .alert("Allow access to more files in “\(library.displayName)”?", isPresented: $confirmBroaderScope) {
            Button("Save Exclusions") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This change can include existing and future files in search, Inbox checks and scans. Agents with access to this library may also see them. Your files stay unchanged.")
        }
        .alert("Couldn’t Save Exclusions", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) { Button("OK", role: .cancel) {} } message: { Text(saveError ?? "") }
    }

    private var inputSection: some View {
        let suggestions = rules.draft.availableSuggestions(from: store.suggestedExclusionFolders(for: library.id))
        return VStack(alignment: .leading, spacing: 8) {
            Text("Folder name or pattern").font(.headline)
            HStack {
                TextField("Folder name or pattern", text: $rules.input)
                    .labelsHidden().textFieldStyle(.roundedBorder).focused($isInputFocused)
                    .accessibilityLabel("Folder name or pattern")
                    .onSubmit { rules.apply() }
                if rules.isEditing {
                    Button(rules.editing != nil ? "Cancel Edit" : "Clear") {
                        rules.clear()
                        isInputFocused = true
                    }.buttonStyle(.link)
                }
                Button(rules.editing == nil ? "Add Rule" : "Update Rule") {
                    rules.apply()
                    isInputFocused = true
                }.buttonStyle(.borderedProminent)
                    .disabled(!rules.hasInput || query == nil)
            }
            if rules.hasSeparators || rules.singleRule {
                Toggle("Treat as one rule", isOn: $rules.singleRule)
                    .font(.callout)
            } else {
                Text("Try Archive, Iceland/Lagoon.md or *.generated.html. Separate rules with commas.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if case .failure(let error) = rules.proposal {
                Label(error.localizedDescription, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.orange)
            }
            if !suggestions.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(suggestions, id: \.self) { path in
                            Button(path, systemImage: "plus") {
                                _ = rules.draft.addPattern(path)
                            }.controlSize(.small).accessibilityLabel("Exclude folder \(path)")
                        }
                    }.padding(.vertical, 2)
                }.disabled(rules.isEditing)
            }
        }
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !registrationUnchanged {
                Label("The library changed. Reopen Exclusions to review its current rules.", systemImage: "exclamationmark.triangle")
            } else if query == nil {
                Text("Finish the rule to preview its effect.")
            } else if failed == query {
                Label("Couldn’t verify this folder. Only new restrictions can be saved.", systemImage: "exclamationmark.triangle")
                Button("Try Again") { retry += 1 }
            } else if let impact {
                Text(rules.hasInput ? "Preview including the rule above" : "Local preview").font(.headline)
                if impact.newlyExcluded.count == 0 && impact.newlyIncluded.count == 0
                    && impact.additionalAgentExclusions.count == 0 && impact.additionalAgentInclusions.count == 0 {
                    Text(query?.proposed == library.exclusions
                        ? "\(impact.remaining) documents included"
                        : "No current documents would change.")
                }
                if impact.remaining == 0 && impact.newlyExcluded.count > 0 {
                    Label("Every current document would be excluded.", systemImage: "exclamationmark.triangle")
                        .fontWeight(.medium)
                }
                change("Newly excluded", impact.newlyExcluded)
                change("Newly included", impact.newlyIncluded)
                change("Additional files hidden from agents", impact.additionalAgentExclusions)
                change("Additional files visible to agents", impact.additionalAgentInclusions)
                if impact.couldBroadenAccess {
                    Label("Removing a rule can expose current or future files to agents with permission.",
                          systemImage: "exclamationmark.triangle").fontWeight(.medium)
                }
            } else {
                ProgressView("Checking paths locally…").controlSize(.small)
            }
            Text("Neon Ink skips excluded files when scanning, searching and checking the Inbox. Agents can’t access them through Neon Ink. The files stay in place.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func change(_ summary: String, _ change: ExclusionInventory.Change) -> some View {
        if change.count > 0 {
            Text("\(summary) · \(change.count)").fontWeight(.medium)
            ForEach(change.sample, id: \.self) { path in
                Text(path).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var patternList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom rules").font(.headline)
            if rules.draft.customPatterns.isEmpty {
                Text("No custom rules").foregroundStyle(.secondary)
            }
            rows(rules.draft.customPatterns)
            Divider()
            DisclosureGroup("Default rules (\(rules.draft.activeDefaultPatterns.count))", isExpanded: $showDefaults) {
                rows(rules.draft.activeDefaultPatterns)
            }
            if !rules.draft.missingDefaultPatterns.isEmpty {
                HStack {
                    Text("\(rules.draft.missingDefaultPatterns.count) defaults removed")
                    Spacer()
                    Button("Restore Missing Defaults") { rules.draft.restoreMissingDefaults() }
                        .disabled(rules.isEditing)
                }
            }
        }
    }

    private func rows(_ patterns: [String]) -> some View {
        ForEach(patterns, id: \.self) { pattern in
            HStack {
                Text(pattern).font(.system(.body, design: .monospaced))
                    .lineLimit(2).truncationMode(.middle).help(pattern)
                Spacer(minLength: 10)
                Button("Edit", systemImage: "pencil") {
                    rules.edit(pattern)
                    isInputFocused = true
                }.accessibilityLabel("Edit rule \(pattern)")
                Button("Remove", systemImage: "minus.circle") {
                    rules.draft.removePattern(pattern)
                }.accessibilityLabel("Remove rule \(pattern)")
            }.padding(.vertical, 3).labelStyle(.iconOnly).buttonStyle(.borderless)
                .disabled(rules.isEditing)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Reset to Defaults") { rules.draft.resetToDefaults() }
                .disabled(rules.isEditing || rules.draft.matchesDefaults)
            Spacer()
            Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
            Button("Save Exclusions") {
                if impact?.couldBroadenAccess == true { confirmBroaderScope = true }
                else { save() }
            }.buttonStyle(.borderedProminent).disabled(!canSave)
                .keyboardShortcut(.return, modifiers: .command)
        }.padding(16)
    }

    private func updatePreview(_ key: Query?) async {
        guard let key else { return }
        do {
            if rules.hasInput { try await Task.sleep(for: .milliseconds(160)) }
            var scan = library
            scan.exclusions = ExclusionInventory.scanRules(saved: library.exclusions, proposed: key.proposed)
            let files: ExclusionInventory
            if let inventory, inventory.scope == LibraryScopeID(scan) {
                files = inventory
            } else {
                files = try await ExclusionInventory.load(scan)
                guard !Task.isCancelled, query == key else { return }
                inventory = files
            }
            let next = try await files.impact(saved: library.exclusions, proposed: key.proposed)
            guard !Task.isCancelled, query == key else { return }
            result = (key, next)
            failed = nil
        } catch {
            guard !Task.isCancelled, query == key else { return }
            result = nil
            failed = key
        }
    }

    private func save() {
        guard canSave else { return }
        if impact?.couldBroadenAccess == true {
            guard let inventory, let identity = LibraryRootIdentity.capture(at: library.rootURL),
                  inventory.identity.matches(identity) else {
                saveError = "The folder changed. Reopen Exclusions and verify it before allowing more access."
                return
            }
        }
        if store.updateLibraryExclusions(id: library.id, exclusions: rules.draft.patterns) {
            onCancel()
        } else {
            saveError = store.statusBanner?.message ?? "Check the folder and try again."
        }
    }
}
