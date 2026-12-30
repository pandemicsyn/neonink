import Accessibility
import NeonInkCore
import NeonInkRendering
import SwiftUI

/// Temporary choices stay in the editor. Only the active recipe is saved.
struct SavedCommandOptionsMemory {
    private var textOptions: SavedCommand?
    private var questionOptions: SavedCommand?
    private var beforeQuestion: SavedCommand?
    private var feedbackFormat: SavedCommandFormat = .original
    private var sourceLink = false
    private var instructions: [SavedCommandFormat: String] = [:]

    mutating func changeInput(_ input: SavedCommandInput, in draft: inout SavedCommand) {
        guard input != draft.input else { return }
        if input == .question {
            beforeQuestion = draft
            draft = (questionOptions ?? SavedCommand(input: .question, format: .rewrite,
                                                     instructions: "Write a short addition based on the selected passages.", choosePhoto: false)).keepingIdentity(of: draft)
            return
        }
        if draft.input == .question {
            questionOptions = draft
            draft = (beforeQuestion ?? SavedCommand()).keepingIdentity(of: draft)
            if draft.input == input { return }
        }
        if draft.input == .feedback { feedbackFormat = draft.format }
        if draft.input.producesText {
            if draft.input != .dictation { sourceLink = draft.includeSource }
            textOptions = draft
        }
        draft.input = input
        if input.producesText {
            let options = textOptions ?? SavedCommand()
            draft.includeSource = input != .dictation && sourceLink
            draft.includeDate = options.includeDate
            draft.tag = options.tag
            draft.destination = options.destination
            changeFormat(options.format, in: &draft)
        } else {
            draft.includeSource = false
            draft.includeDate = false
            draft.tag = ""
            draft.destination = .privateDraft
            changeFormat(input == .reading ? .reading : feedbackFormat, in: &draft)
        }
    }

    mutating func changeFormat(_ format: SavedCommandFormat, in draft: inout SavedCommand) {
        instructions[draft.format] = draft.instructions
        draft.format = format
        draft.instructions = instructions[format] ?? (format == .rewrite ? format.prompt ?? "" : "")
    }
}

private extension SavedCommand {
    func keepingIdentity(of draft: SavedCommand) -> Self {
        var result = self
        result.id = draft.id
        result.name = draft.name
        result.shortcut = draft.shortcut
        return result
    }
}

struct SavedCommandEditor: View {
    let store: SavedCommandStore
    let app: AppStore
    let colors: ThemePaletteColors
    let previewInput: (SavedCommandInput) -> String?
    let close: () -> Void
    let run: ((SavedCommand) -> Void)?

    /// The saved version when editing began. A parent update must not refresh
    /// this, or saving could quietly replace or restore someone's later change.
    @State private var original: SavedCommand?
    /// Checked when it was chosen. An unchanged pin can stay while its library is offline.
    @State private var savedDestination: SavedCommandDestination?
    @State private var draft: SavedCommand
    @State private var failure: String?
    @State private var needsReload: Bool
    @State private var reloadNotice: String?
    @State private var choosing = false
    @State private var showExtras = false
    @State private var markdown = false
    @State private var options = SavedCommandOptionsMemory()
    @FocusState private var nameFocused: Bool

    init(store: SavedCommandStore, app: AppStore, colors: ThemePaletteColors, initial: SavedCommand,
         previewInput: @escaping (SavedCommandInput) -> String?, close: @escaping () -> Void,
         run: ((SavedCommand) -> Void)?) {
        self.store = store
        self.app = app
        self.colors = colors
        self.previewInput = previewInput
        self.close = close
        self.run = run
        let saved = store.commands.first { $0.id == initial.id }
        _original = State(initialValue: saved)
        _savedDestination = State(initialValue: saved?.destination)
        _draft = State(initialValue: initial)
        _failure = State(initialValue: store.loadError)
        _needsReload = State(initialValue: store.loadError != nil)
    }

    var body: some View {
        if choosing {
            SavedDestinationPicker(app: app, colors: colors, cancel: { choosing = false }) { destination in
                draft.destination = destination
                choosing = false
            }
        } else {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: draft.symbol).foregroundStyle(colors.accent.swiftUIColor).accessibilityHidden(true)
                    TextField("Command name", text: $draft.name).textFieldStyle(.roundedBorder)
                        .font(.title3.bold()).focused($nameFocused)
                        .accessibilityLabel("Command name")
                    Picker("Shortcut", selection: $draft.shortcut) {
                        Text("No shortcut").tag(SavedCommandShortcut?.none)
                        ForEach(SavedCommandShortcut.allCases, id: \.self) { key in
                            let used = store.commands.contains { $0.id != draft.id && $0.shortcut == key }
                            Text(used ? key.label + " (in use)" : key.label)
                                .tag(Optional(key)).disabled(used)
                                .accessibilityLabel(key.spokenLabel + (used ? ", in use" : ""))
                        }
                    }.labelsHidden().fixedSize().help("Keyboard shortcut")
                }.padding()
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        steps
                        preview
                    }.padding()
                }
                Divider()
                if let message = failure ?? reloadNotice {
                    HStack(alignment: .firstTextBaseline) {
                        Text(message).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if needsReload {
                            if store.loadError != nil { Button("Show in Finder", action: store.showInFinder) }
                            Button("Reload", action: reload).help("Check the saved commands again and keep your edits")
                        }
                    }.padding([.horizontal, .top])
                }
                HStack {
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                    Spacer()
                    if run != nil, !needsReload {
                        Button("Save & Try") { save(tryNow: true) }.keyboardShortcut(.return, modifiers: .command)
                    }
                    Button("Save") { save(tryNow: false) }.keyboardShortcut(.defaultAction).disabled(needsReload)
                }.padding()
            }
            .onExitCommand(perform: cancel)
            .task {
                // Let the list's field editor finish handling Return first.
                await Task.yield()
                if !Task.isCancelled { nameFocused = true }
            }
            .onChange(of: draft) { if !needsReload { failure = nil } }
        }
    }

    private func cancel() {
        guard !QuickOpenSheet.repeatingKey else { return }
        close()
    }

    private func row(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack {
            Text(label).fixedSize().accessibilityHidden(true)
            Spacer(minLength: 8)
            value()
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 12) {
            row("Start with") {
                Picker("Start with", selection: Binding(get: { draft.input }, set: changeInput)) {
                    ForEach(SavedCommandInput.allCases, id: \.self) { Text($0.label).tag($0) }
                }.labelsHidden()
            }
            Divider()
            if draft.input == .reading {
                readingSettings
            } else if draft.input == .question {
                TextField("Reusable instructions", text: $draft.instructions, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder)
                Toggle("Include source links", isOn: $draft.includeSource)
                Toggle("Choose a linked photo", isOn: Binding(get: { draft.choosePhoto == true }, set: { draft.choosePhoto = $0 }))
                destination
                Text("Type or dictate a new question each time. Choose the passages and check the addition before saving.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                row("Format") {
                    Picker("Format", selection: Binding(get: { draft.format }, set: changeFormat)) {
                        ForEach(draft.input.formats, id: \.self) { format in
                            Text(draft.input == .feedback && format == .original ? "Only the changes" : format.label)
                                .tag(format)
                        }
                    }.labelsHidden()
                }
                if let prompt = draft.format.prompt {
                    if draft.format == .rewrite {
                        TextField("What should change?", text: $draft.instructions, prompt: Text(prompt), axis: .vertical)
                            .lineLimit(2...6).textFieldStyle(.roundedBorder)
                            .accessibilityLabel("What should change?")
                    } else {
                        if let summary = draft.format.instructionSummary {
                            Text(summary).foregroundStyle(colors.mutedText.swiftUIColor)
                        }
                        DisclosureGroup("Show Instructions") {
                            Text(prompt).textSelection(.enabled)
                        }
                        TextField("Extra instructions", text: $draft.instructions, axis: .vertical)
                            .lineLimit(2...5).textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Extra instructions")
                    }
                    if let issue = draft.runIssue {
                        Label(issue, systemImage: "exclamationmark.triangle").font(.callout)
                    }
                    Label("You’ll check the text and service before anything is sent.", systemImage: "arrow.up.circle")
                        .font(.callout)
                }
                if draft.input == .feedback {
                    Label("Uses a shared comment and both passages. You can keep the result in an unsaved note.", systemImage: "lock")
                } else {
                    Divider()
                    DisclosureGroup(isExpanded: $showExtras) {
                        VStack(alignment: .leading, spacing: 8) {
                            if draft.input != .dictation {
                                Toggle("Link to original note", isOn: $draft.includeSource)
                            }
                            Toggle("Today’s date", isOn: $draft.includeDate)
                            TextField("Tag", text: $draft.tag, prompt: Text("Tag, such as research"))
                                .textFieldStyle(.roundedBorder).accessibilityLabel("Tag")
                        }.padding(.top, 6)
                    } label: {
                        HStack {
                            Text("Include").fixedSize()
                            Spacer()
                            if !showExtras {
                                Text(extrasSummary).foregroundStyle(colors.mutedText.swiftUIColor).lineLimit(1)
                            }
                        }
                    }
                    Divider()
                    destination
                }
            }
        }
        .padding(14).background(colors.listBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 12))
    }

    private var extrasSummary: String {
        var parts: [String] = []
        if draft.includeSource { parts.append("Link to original note") }
        if draft.includeDate { parts.append("Today’s date") }
        if let tag = MarkdownMetadata.validTag(draft.tag) { parts.append("#" + tag) }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        return draft.input == .dictation ? "Date or tag" : "Link, date or tag"
    }

    private var chosenNote: DocumentID? {
        if case .chosen(let id, _, _) = draft.destination { return id }
        return nil
    }

    private var destination: some View {
        VStack(alignment: .leading) {
            HStack {
                Text("Destination")
                Spacer()
                Menu {
                    ForEach(draft.input == .question ? [SavedCommandDestination.ask] : [.ask, .current, .newNote, .privateDraft, .clipboard], id: \.self) { rule in
                        Button(rule.label) { draft.destination = rule }
                    }
                    Button(chosenNote == nil ? "Choose Note…" : "Change Note…") { choosing = true }
                } label: {
                    Text(chosenNote == nil ? draft.destination.label : "End of chosen note").lineLimit(1)
                }.accessibilityLabel("Destination, " + draft.destination.label)
            }
            if let id = chosenNote {
                Text(app.libraryLabel(for: id.libraryID) + " › " + id.relativePath)
                    .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
            }
        }
    }

    private var readingSettings: some View {
        let themes = ThemeCatalog.builtInThemes + app.appearance.customThemes
        return Group {
            row("Typeface") {
                Picker("Typeface", selection: $draft.reading.typeface) {
                    ForEach(ReadingTypeface.allCases) { Text($0.displayName).tag($0) }
                }.labelsHidden()
            }
            HStack {
                Text("Text size").accessibilityHidden(true)
                Spacer()
                Text("\(Int(draft.reading.fontSize)) pt").monospacedDigit().accessibilityHidden(true)
                Stepper("Text size", value: $draft.reading.fontSize,
                        in: ReadingTypographySettings.fontSizeRange, step: 1)
                    .labelsHidden()
                    .accessibilityValue("\(Int(draft.reading.fontSize)) points")
            }
            row("Theme") {
                Picker("Theme", selection: $draft.reading.themeID) {
                    if !themes.contains(where: { $0.id == draft.reading.themeID }) {
                        Text("Missing theme · Using Parchment").tag(draft.reading.themeID)
                    }
                    ForEach(themes) { Text($0.name).tag($0.id) }
                }.labelsHidden()
            }
            row("Show sidebar") {
                Toggle("Show sidebar", isOn: $draft.reading.sidebarVisible).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .accessibilityLabel("Show sidebar")
            }
            Text("Your usual view returns when you end the session or open another note.").font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
        }
    }

    @ViewBuilder private var preview: some View {
        if draft.input == .reading {
            let theme = draft.reading.resolvedTheme(customThemes: app.appearance.customThemes)
            let palette = ThemeCatalog.resolveColors(for: theme)
            Text(previewInput(.reading).map { String($0.prefix(260)) } ?? "The wind dropped, and the lake held the whole sky.")
                .font(Font(draft.reading.typeface.nsFont(size: draft.reading.fontSize)))
                .foregroundStyle(palette.text.swiftUIColor)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
                .background(palette.readerBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 10))
        } else if draft.input.producesText, !draft.format.requiresModel {
            if let input = localPreviewInput, !input.text.isEmpty {
                if input.text.utf8.count <= 64_000, let result = draft.localResult(input.text, mergeContinuations: input.mergeContinuations) {
                    let source = draft.includeSource ? app.currentDocumentID : nil
                    let link = source.flatMap { QuickOpenTextInput.sourceLink(for: $0, in: app) }
                    let output = draft.decorated(result, sourceLink: link, appending: draft.destination == .current || chosenNote != nil)
                    if output.isEmpty {
                        Text(draft.format == .openTasks ? "No open tasks in this text." : "There’s nothing to use in this text.")
                    } else {
                        HStack {
                            Text("Preview").font(.headline)
                            Spacer()
                            Picker("Preview", selection: $markdown) {
                                Text("Note").tag(false)
                                Text("Markdown").tag(true)
                            }.labelsHidden().pickerStyle(.segmented).fixedSize()
                        }
                        SavedCommandPreview(output: output, markdown: markdown, colors: colors,
                                            sourceLink: link, sourceName: source?.fileName)
                    }
                } else { Text("Run the command to see the result.") }
            } else {
                switch draft.input {
                case .dictation: Label("Dictate when you run the command.", systemImage: "mic")
                case .selection: Text("Select text in a note before running this command.")
                case .note: Text("Open a Markdown note before running this command.")
                case .feedback, .reading, .question: EmptyView()
                }
            }
        }
    }

    private var localPreviewInput: (text: String, mergeContinuations: Bool)? {
        if draft.input == .selection, draft.format == .checklist || draft.format == .openTasks {
            // Preview the same indentation and paragraph boundaries as the run.
            guard let input = try? QuickOpenTextInput.capture(.selection, in: app) else { return nil }
            return (input.checklistText, input.canReplaceSelection)
        }
        return previewInput(draft.input).map { ($0, true) }
    }

    private func changeInput(_ input: SavedCommandInput) {
        options.changeInput(input, in: &draft)
    }

    private func changeFormat(_ format: SavedCommandFormat) {
        options.changeFormat(format, in: &draft)
    }

    private func save(tryNow: Bool) {
        // Holding Return to open a command must not save it too.
        guard !needsReload, !QuickOpenSheet.repeatingKey else { return }
        do {
            let saved = try store.save(draft, replacing: original, savedDestination: savedDestination,
                                       running: tryNow, destinationMatches: app.matchesSavedDestination)
            original = saved
            savedDestination = saved.destination
            draft = saved
            failure = nil
            reloadNotice = nil
            needsReload = false
            if tryNow, let run { run(saved) } else { close() }
        } catch {
            needsReload = (error as? SavedCommandError)?.needsReload ?? false
            show(error.localizedDescription)
        }
    }

    /// Refresh the comparison, never the draft. Saving after this is a
    /// deliberate choice because the message says what it will replace.
    private func reload() {
        store.reload()
        if let error = store.loadError {
            show(error)
            return
        }
        needsReload = false
        failure = nil
        let latest = store.commands.first { $0.id == draft.id }
        if latest != original {
            reloadNotice = latest == nil
                ? "This command was deleted. Your edits are still here. Save to add it again."
                : "This command changed. Your edits are still here. Save to replace the newer version, or cancel to keep it."
            // A run may have verified the same note again. Keep that newer pin with the draft.
            if draft.destination == savedDestination, case .chosen(let id, _, _) = draft.destination,
               let latest, case .chosen(let latestID, _, _) = latest.destination, id == latestID {
                draft.destination = latest.destination
                savedDestination = latest.destination
            }
            original = latest
        } else if reloadNotice == nil {
            reloadNotice = "Saved commands are up to date. Your edits are still here."
        }
        if let reloadNotice { AccessibilityNotification.Announcement(reloadNotice).post() }
    }

    private func show(_ message: String) {
        failure = message
        AccessibilityNotification.Announcement(message).post()
    }
}
