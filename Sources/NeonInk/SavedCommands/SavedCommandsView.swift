import Accessibility
import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct SavedCommandsView: View {
    let store: SavedCommandStore
    let app: AppStore
    let colors: ThemePaletteColors
    let previewInput: (SavedCommandInput) -> String?
    let cancel: () -> Void
    let run: (SavedCommand) -> Void

    @State private var draft: SavedCommand?
    @State private var deletion: SavedCommand?
    @State private var failure: String?
    @State private var needsReload = false
    @State private var selection: UUID?
    @State private var optionsRequest: (command: UUID, token: UUID)?
    @State private var focusRequest = 0
    @State private var examples = SavedCommand.examples
    @State private var filter = ""
    @State private var showingExamples = false

    init(store: SavedCommandStore, app: AppStore, colors: ThemePaletteColors,
         previewInput: @escaping (SavedCommandInput) -> String? = { _ in nil },
         cancel: @escaping () -> Void, run: @escaping (SavedCommand) -> Void) {
        self.store = store
        self.app = app
        self.colors = colors
        self.previewInput = previewInput
        self.cancel = cancel
        self.run = run
    }

    var body: some View {
        Group {
            // Keep an open draft even if a reload can't read the saved file.
            if let draft {
                SavedCommandEditor(store: store, app: app, colors: colors, initial: draft,
                                   previewInput: previewInput, close: { finishEditing(draft) }, run: run)
                    .id(draft.id)
            } else if let error = store.loadError, store.commands.isEmpty {
                VStack(spacing: 16) {
                    Label("Saved commands unavailable", systemImage: "exclamationmark.triangle").font(.headline)
                    Text(error).multilineTextAlignment(.center)
                    HStack {
                        Button("Close", action: cancel).keyboardShortcut(.cancelAction)
                        Button("Show in Finder", action: store.showInFinder)
                        Button("Try Again") {
                            guard !QuickOpenSheet.repeatingKey else { return }
                            store.reload()
                            if let error = store.loadError { announce(error) }
                        }.keyboardShortcut(.defaultAction)
                    }
                }.padding().onAppear { announce("Saved commands unavailable. " + error) }
            } else {
                library
            }
        }
        .frame(minWidth: 380, idealWidth: 580, maxWidth: 640, minHeight: 340, idealHeight: 438, maxHeight: 560)
        .foregroundStyle(colors.text.swiftUIColor)
        .tint(colors.accent.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor)
    }

    private var commands: [SavedCommand] { store.commands.filter(matches) }

    /// Searching covers the examples too, even while their group is closed.
    private var exampleMatches: [SavedCommand] {
        store.loadError == nil && (showingExamples || store.commands.isEmpty || !filter.isEmpty) ? examples.filter(matches) : []
    }

    private func matches(_ command: SavedCommand) -> Bool {
        filter.isEmpty || command.name.localizedStandardContains(filter)
    }

    private var library: some View {
        let commands = commands, exampleMatches = exampleMatches
        let rows = commands + exampleMatches
        let selected = rows.first { $0.id == selection } ?? rows.first
        return VStack(spacing: 0) {
            HStack {
                Text("Saved Commands").font(.title3.bold()).lineLimit(1)
                Spacer()
                if store.loadError == nil {
                    Button("New Command") { open(SavedCommand()) }.keyboardShortcut("n").help("New command (⌘N)")
                }
                Button("Done", action: cancel).keyboardShortcut(.cancelAction)
            }.padding([.horizontal, .top])
            SavedCommandSearchField(placeholder: "Find a command", text: Binding(get: { filter }, set: {
                filter = $0
                selection = nil
            }), focusRequest: focusRequest, move: move, submit: {
                if let command = liveSelection { edit(command) }
            }, cancel: cancel, actions: {
                guard store.loadError == nil, let command = liveSelection, self.commands.contains(command) else { return false }
                selection = command.id
                optionsRequest = (command.id, UUID())
                return true
            })
            .accessibilityHint(store.loadError == nil
                ? "Use the arrow keys to choose a command and Return to edit it. Press Command Return to run it or Right Arrow for more actions."
                : "Use the arrow keys to choose a command and Command Return to run it.")
            .padding()
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    // Every row stays mounted so the selected row's shortcut works after scrolling.
                    VStack(alignment: .leading, spacing: 2) {
                        if store.commands.isEmpty, filter.isEmpty {
                            Text("Choose an example to make it your own.")
                                .foregroundStyle(colors.mutedText.swiftUIColor).padding(.bottom, 6)
                        } else if rows.isEmpty {
                            Text("No matching commands.").padding(.vertical)
                        }
                        ForEach(commands) { row($0, selected: $0.id == selected?.id) }
                        if store.loadError == nil, !store.commands.isEmpty, filter.isEmpty {
                            DisclosureGroup("Start from an example", isExpanded: $showingExamples) {
                                exampleRows(exampleMatches, selected: selected)
                            }.padding(.top, 8)
                        } else if !exampleMatches.isEmpty {
                            if !store.commands.isEmpty {
                                Text("Examples").font(.headline).accessibilityAddTraits(.isHeader).padding(.top, 8)
                            }
                            exampleRows(exampleMatches, selected: selected)
                        }
                    }.padding(.horizontal).padding(.vertical, 10)
                }
                .onChange(of: selection) { _, next in if let next { proxy.scrollTo(next) } }
                .onAppear { if let selection { proxy.scrollTo(selection) } }
            }
            if let failure = store.loadError ?? failure {
                Divider()
                HStack(alignment: .firstTextBaseline) {
                    Text(failure).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    if store.loadError != nil { Button("Show in Finder", action: store.showInFinder) }
                    if needsReload || store.loadError != nil {
                        Button("Reload") {
                            store.reload()
                            if let error = store.loadError { announce(error) }
                            self.failure = nil
                            needsReload = false
                            focusRequest += 1
                        }
                    }
                }.padding()
            }
        }
        .alert("Delete “\(deletion?.name ?? "")”?", isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }), presenting: deletion) { command in
            Button("Cancel", role: .cancel) { focusRequest += 1 }
            Button("Delete", role: .destructive) { perform { try store.delete(id: command.id) }; focusRequest += 1 }
        } message: { _ in Text("This permanently deletes the command and its shortcut from this Mac. Your notes stay unchanged.") }
    }

    private func row(_ command: SavedCommand, selected: Bool) -> some View {
        HStack {
            Button { edit(command) } label: { summary(command) }
                .buttonStyle(.plain).accessibilityHint(store.loadError == nil ? "Edit command" : "View command")
                .accessibilityAddTraits(selected ? .isSelected : [])
            Button(command.runIssue == nil ? "Run" : "Fix…") {
                // The shortcut may still belong to the previously highlighted
                // row until SwiftUI redraws after an arrow or filter change.
                if selected {
                    if let target = liveSelection, commands.contains(target) { start(target) }
                } else {
                    start(command)
                }
            }
            .keyboardShortcut(selected ? KeyboardShortcut(.return, modifiers: .command) : nil)
            .help(command.runIssue ?? "Run (⌘↩)")
            .accessibilityLabel((command.runIssue == nil ? "Run " : "Fix ") + command.name)
            if store.loadError == nil {
                SavedCommandOptions(
                    name: command.name, request: optionsRequest?.command == command.id ? optionsRequest?.token : nil,
                    edit: { edit(command) },
                    duplicate: { perform { selection = try store.duplicate(id: command.id).id } },
                    delete: { deletion = command }
                ).fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .background(selected ? colors.selection.swiftUIColor : .clear, in: RoundedRectangle(cornerRadius: 8))
        .id(command.id)
    }

    private func exampleRows(_ examples: [SavedCommand], selected: SavedCommand?) -> some View {
        ForEach(examples) { command in
            let selected = selected?.id == command.id
            Button { edit(command) } label: {
                HStack {
                    summary(command)
                    Image(systemName: "chevron.right").foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 8)
                .background(selected ? colors.selection.swiftUIColor : .clear, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain).accessibilityHint("Customize this example")
            .accessibilityAddTraits(selected ? .isSelected : []).id(command.id)
        }
    }

    private func detail(_ command: SavedCommand) -> String {
        if command.runIssue != nil { return "Shorten the instructions before running" }
        let parts = [command.input.label, command.format.requiresModel ? "Uses AI" : "On this Mac", command.shortcut?.label]
        return parts.compactMap(\.self).joined(separator: " · ")
    }

    private func spoken(_ command: SavedCommand) -> String {
        let text = command.name + ", " + detail(command)
        guard let shortcut = command.shortcut else { return text }
        return text.replacingOccurrences(of: shortcut.label, with: shortcut.spokenLabel)
    }

    private func summary(_ command: SavedCommand) -> some View {
        HStack(spacing: 12) {
            Image(systemName: command.symbol).frame(width: 24).foregroundStyle(colors.accent.swiftUIColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(command.name).font(.headline).lineLimit(2)
                Text(detail(command)).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5).contentShape(Rectangle())
        .accessibilityElement(children: .ignore).accessibilityLabel(spoken(command))
    }

    private var liveSelection: SavedCommand? {
        let rows = commands + exampleMatches
        return rows.first { $0.id == selection } ?? rows.first
    }

    private func move(_ step: Int) {
        var rows = commands + exampleMatches
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == selection } ?? 0
        // Continue past the last command into the examples.
        if store.loadError == nil, step > 0, index == rows.count - 1, filter.isEmpty, !store.commands.isEmpty, !showingExamples {
            showingExamples = true
            rows += examples
        }
        let next = rows[max(0, min(rows.count - 1, index + step))]
        selection = next.id
        announce((examples.contains(next) ? "Example, " : "") + spoken(next))
    }

    private func finishEditing(_ command: SavedCommand) {
        if let saved = store.commands.first(where: { $0.id == command.id }) {
            if !matches(saved) { filter = "" }
            selection = saved.id
        }
        draft = nil
    }

    private func open(_ command: SavedCommand) {
        failure = nil
        needsReload = false
        draft = command
    }

    private func edit(_ command: SavedCommand) {
        guard !QuickOpenSheet.repeatingKey else { return }
        selection = command.id
        var command = command
        // Each customized example is a new command.
        if examples.contains(where: { $0.id == command.id }) { command.id = UUID() }
        open(command)
    }

    private func start(_ command: SavedCommand) {
        guard !QuickOpenSheet.repeatingKey else { return }
        if let issue = command.runIssue {
            edit(command)
            announce(issue)
        } else {
            run(command)
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            failure = nil
            needsReload = false
        } catch {
            failure = error.localizedDescription
            needsReload = (error as? SavedCommandError)?.needsReload ?? false
            announce(error.localizedDescription)
        }
    }

    private func announce(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }
}
