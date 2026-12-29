import NeonInkCore
import NeonInkKit
import SwiftUI

extension WritingChoice {
    var recipient: String {
        switch kind {
        case .claude: "Anthropic via Claude Code (\(name))"
        case .codex: "OpenAI via Codex (\(name))"
        case .openRouter: "OpenRouter and the provider of \(name)"
        }
    }
}

enum WritingFeature: String, Identifiable {
    case autocomplete = "Autocomplete"
    case voice = "Write by Voice"
    var id: String { rawValue }
    var isVoice: Bool { self == .voice }
}

struct SuggestionSettingsView: View {
    let store: AppStore
    @State var editing: WritingFeature? = nil
    @State private var options = false
    @State private var error: String?
    private var service: SuggestionService { store.suggestionService }
    private var speech: EditorDictation { store.sourceEditor.dictation }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Writing").font(.title2.bold())
                Text("Choose how Neon Ink helps you write. Each feature works independently.").writingDetail()
                if let error { Text(error).foregroundStyle(.red) }
                feature(.autocomplete)
                feature(.voice)
                HStack(spacing: 12) {
                    symbol("mic", .mint)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Dictation").font(.headline).accessibilityAddTraits(.isHeader)
                        Text("\(speech.models.provider.rawValue) · ⌃⇧\(speech.commandShortcut(write: false, writeFirst: service.voiceEnabled).uppercased())").writingDetail()
                        Text("Insert what you say. Dictation runs on this Mac and needs no AI provider.").writingDetail()
                    }
                    Spacer()
                    Button("Options…") { options = true }
                        .popover(isPresented: $options) {
                            DictationSettings(writeFirst: service.voiceEnabled, voice: speech, models: speech.models).disabled(speech.active)
                        }
                }.writingCard()
            }.padding(24)
        }
    }

    private func symbol(_ icon: String, _ color: Color) -> some View {
        Image(systemName: icon).font(.title3).foregroundStyle(color).frame(width: 34, height: 34)
            .background(color.opacity(0.13), in: .rect(cornerRadius: 9)).accessibilityHidden(true)
    }

    private func feature(_ feature: WritingFeature) -> some View {
        let voice = feature.isVoice
        let choice = voice ? service.voiceChoice : service.autocomplete
        let count = store.libraries.filter { service.isOn(for: $0.id) }.count
        let enabled = voice ? service.voiceEnabled : !service.autocompletePaused && service.isReady && count > 0
        let expanded = editing == feature
        let accent = voice ? Color.purple : .cyan
        return VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 12) {
                symbol(voice ? "waveform" : "text.append", accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(feature.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
                    if let choice {
                        let scope = voice ? "Default · ⌃⇧\(speech.shortcut.uppercased())" : (count == 1 ? "1 library" : "\(count) libraries")
                        Text("\(choice.kind.title) · \(choice.name) · \(enabled ? scope : "Off")").writingDetail()
                    } else {
                        Text(voice ? "Talk naturally to write or edit your note." : "See the next few words as you type.").writingDetail()
                    }
                }
                Spacer()
                Button(expanded ? "Close" : (choice == nil ? "Set Up…" : "Edit…")) {
                    error = nil
                    editing = expanded ? nil : feature
                }.accessibilityLabel("\(expanded ? "Close" : "Configure") \(feature.rawValue)")
                if !expanded, choice != nil {
                    Toggle(feature.rawValue, isOn: Binding(get: { enabled }, set: { value in
                        error = nil
                        if value { editing = feature; return }
                        do {
                            if voice { try service.setVoiceEnabled(false) } else { try service.pauseAutocomplete() }
                        } catch { self.error = error.localizedDescription }
                    })).labelsHidden().toggleStyle(.switch)
                }
            }
            if !voice, let problem = service.problem { Text(problem.localizedDescription).writingDetail() }
            if expanded {
                WritingSetup(store: store, feature: feature, choice: choice) { editing = nil }
            } else if choice == nil {
                WritingExample(voice: voice, accent: accent)
            }
        }.writingCard()
    }
}

private extension View {
    func writingDetail() -> some View {
        foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    func writingNotice() -> some View {
        font(.callout).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(11).background(.background.opacity(0.65), in: .rect(cornerRadius: 8))
    }

    func writingCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 12))
    }
}

private struct WritingExample: View {
    let voice: Bool
    let accent: Color
    @State private var applied = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        HStack {
            if voice {
                Image(systemName: applied ? "checkmark.square" : "waveform").foregroundStyle(accent)
                Text(applied ? "Book the train" : "“Mark the train booking as done.”")
                    .foregroundStyle(applied ? accent : .primary)
            } else {
                Text("Meet me at \(Text("the station at noon.").foregroundStyle(applied ? accent : .secondary))")
            }
            Spacer()
            Button(applied ? "Reset" : (voice ? "Preview Edit" : "Try Tab")) {
                withAnimation(reduced ? nil : .easeOut(duration: 0.18)) { applied.toggle() }
            }.buttonStyle(.link)
        }.padding(11).background(.background.opacity(0.65), in: .rect(cornerRadius: 8))
    }
}

private struct WritingSetup: View {
    let store: AppStore
    let feature: WritingFeature
    let close: () -> Void
    @State private var draft: WritingChoice?
    @State private var selected: Set<UUID>
    @State private var prompt: String
    @State private var key = ""
    @State private var picking = false
    @State private var removing = false
    @State private var message: String?
    @State private var testing = false
    private var service: SuggestionService { store.suggestionService }
    private var voice: Bool { feature.isVoice }
    private var ids: [UUID] { store.libraries.map(\.id) }

    init(store: AppStore, feature: WritingFeature, choice: WritingChoice?, close: @escaping () -> Void) {
        self.store = store
        self.feature = feature
        self.close = close
        _draft = State(initialValue: choice)
        _prompt = State(initialValue: store.suggestionService.voiceInstructions)
        _selected = State(initialValue: Set(store.libraries.map(\.id).filter {
            store.suggestionService.preselectLibraries ? !store.offlineLibraryIDs.contains($0) : store.suggestionService.isOn(for: $0)
        }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            LabeledContent("Provider") {
                Picker("Provider", selection: Binding(get: { draft?.kind }, set: { kind in
                    draft = kind.map { WritingChoice(kind: $0) }
                    key = ""
                    message = nil
                })) {
                    Text("Choose a provider…").tag(SuggestionServiceKind?.none)
                    ForEach(SuggestionServiceKind.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }.labelsHidden().accessibilityIdentifier("settings.suggestions.service")
            }
            if let choice = draft {
                if choice.kind == .openRouter {
                    router
                } else {
                    Text(choice.kind == .claude ? "Uses your Claude Code sign-in. Plan limits apply." : "Uses your ChatGPT sign-in through Codex. Plan limits apply.").writingDetail()
                    LabeledContent("Model") {
                        Picker("Model", selection: Binding(get: { choice.tool }, set: { draft?.tool = $0 })) {
                            ForEach(WritingChoice.options(choice.kind), id: \.self) { tool in
                                Text(WritingChoice(kind: choice.kind, tool: tool).name).tag(Optional(tool))
                            }
                        }.labelsHidden()
                    }
                }
                if choice.kind != .openRouter || (service.hasKey && choice.model != nil) {
                    controls(choice)
                }
            } else {
                Text("Choose Claude Code or Codex to use your existing sign-in, or OpenRouter to use an API key.").writingDetail()
            }
            if let message { Text(message).writingDetail() }
        }
        .disabled(testing || service.changingKey)
        .onDisappear { key = "" }
        .onChange(of: draft) { old, new in
            // A catalog refresh can change prices without changing the user's selection.
            if old?.kind != new?.kind || old?.model?.id != new?.model?.id || old?.routing != new?.routing || old?.tool != new?.tool {
                message = nil
            }
        }
        .onChange(of: service.models) { _, models in
            if let id = draft?.model?.id, let updated = models.first(where: { $0.id == id }) { draft?.model = updated }
        }
        .onChange(of: ids) { old, new in
            selected.formIntersection(new)
            if service.preselectLibraries { selected.formUnion(Set(new).subtracting(old).subtracting(store.offlineLibraryIDs)) }
        }
        .onChange(of: draft?.kind == .openRouter && service.hasKey, initial: true) { _, needsCatalog in
            // The public catalog is shared. Switching setup cards must not cancel its download.
            if needsCatalog, service.models.isEmpty { Task { await loadModels() } }
        }
    }

    @ViewBuilder private var router: some View {
        Text("OpenRouter charges for each request, even if you dismiss the answer. Both writing features share the same API key.").writingDetail()
        if service.hasKey {
            HStack {
                Label("Saved in Keychain", systemImage: "key")
                Spacer()
                Button("Remove Key…") { removing = true }
                    .confirmationDialog("Remove the OpenRouter key for both features?", isPresented: $removing) {
                        Button("Remove Key", role: .destructive) { changeKey(nil) }
                    }
            }
            HStack {
                Text("Model")
                Spacer()
                if service.loadingModels { ProgressView().controlSize(.small) }
                else if service.models.isEmpty { Button("Load Models") { message = nil; Task { await loadModels() } } }
                else {
                    Button(draft?.model?.name ?? "Choose Model…") { picking = true }
                        .lineLimit(1)
                        .popover(isPresented: $picking) {
                            SuggestionModelPicker(models: service.models, selected: draft?.model?.id, voice: voice) {
                                draft?.model = $0
                                picking = false
                            }
                        }
                }
            }
            if let model = draft?.model, !service.models.isEmpty, !service.models.contains(where: { $0.id == model.id }) {
                Text("This model is no longer listed. Choose another model.").writingDetail()
            }
            if draft?.model != nil {
                Picker("Prioritize", selection: Binding(get: { draft?.routing ?? .speed }, set: { draft?.routing = $0 })) {
                    ForEach(SuggestionRouting.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).fixedSize()
                Text((draft?.routing ?? .speed).explanation).writingDetail()
            }
        } else {
            HStack {
                SecureField("Paste your OpenRouter API key", text: $key)
                    .onSubmit { if !key.isEmpty { changeKey(key) } }
                Button("Save in Keychain") { changeKey(key) }.disabled(key.isEmpty)
            }
            Link("Get a key from OpenRouter", destination: URL(string: "https://openrouter.ai/settings/keys")!)
        }
    }

    @ViewBuilder private func controls(_ choice: WritingChoice) -> some View {
        if voice {
            DisclosureGroup("Editing instructions") {
                TextEditor(text: $prompt).frame(height: 84).padding(6).accessibilityLabel("Editing instructions")
                Button("Restore Default") { prompt = VoiceEdit.defaultInstructions }
            }
            Text("Write by Voice becomes the default for ⌃⇧\(store.sourceEditor.dictation.shortcut.uppercased()). Press ⌃⇧E for local dictation.").fixedSize(horizontal: false, vertical: true)
            Text("When you finish recording, Neon Ink sends your transcript, full note, selection, cursor position and instructions to \(choice.recipient). Audio stays on your Mac. Undo changes with ⌘Z.").foregroundStyle(.secondary).writingNotice()
        } else {
            Text(choice.kind.disclosure + " Excluded notes stay private.").foregroundStyle(.secondary).writingNotice()
            if store.libraries.isEmpty {
                Button("Add Library…") { store.presentAddLibraryPanel() }
            } else {
                Text("Enable in these libraries").fontWeight(.medium)
                ForEach(store.libraries) { library in
                    let id = library.id
                    Toggle(library.displayName, isOn: Binding(get: { selected.contains(id) }, set: { on in
                        if on { selected.insert(id) } else { selected.remove(id) }
                    })).disabled(store.offlineLibraryIDs.contains(id) && !selected.contains(id))
                        .help(library.rootPath)
                }
            }
        }
        HStack {
            Button("Cancel", action: close)
            Spacer()
            if !voice {
                Button(testing ? "Testing…" : "Test") {
                    message = nil
                    testing = true
                    Task {
                        defer { testing = false }
                        do { try await service.testAutocomplete(choice); message = "The service answered the sample sentence." }
                        catch is CancellationError {}
                        catch { message = error.localizedDescription }
                    }
                }.help("Send a sample sentence to this model.")
            }
            if !voice, selected.isEmpty {
                Text("Choose a library to enable Autocomplete.").writingDetail()
            } else {
                let active = voice ? service.voiceEnabled : service.isReady && !service.autocompletePaused && ids.contains(where: service.isOn)
                Button(active ? "Save Changes" : "Enable \(feature.rawValue)") {
                    do {
                        if voice { try service.configureVoice(choice, instructions: prompt) }
                        else { try service.configureAutocomplete(choice, libraries: selected) }
                        close()
                    } catch { message = error.localizedDescription }
                }.buttonStyle(.borderedProminent)
                    .disabled(choice.kind == .openRouter && !service.models.isEmpty && !service.models.contains { $0.id == choice.model?.id })
            }
        }
    }

    private func loadModels() async {
        do { try await service.loadModels(selectDefault: false) }
        catch {
            if message == nil, draft?.kind == .openRouter, service.hasKey, !Task.isCancelled {
                message = "Couldn’t load OpenRouter models. Check your connection and try again."
            }
        }
    }

    private func changeKey(_ value: String?) {
        message = nil
        key = ""
        Task {
            do { try await service.replaceKey(with: value) }
            catch { message = error.localizedDescription }
        }
    }
}

extension SuggestionServiceKind {
    var title: String {
        switch self {
        case .openRouter: "OpenRouter"
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
    }

    /// Says who receives the text before anyone turns on a library.
    var disclosure: String {
        let sent = "When you pause, Neon Ink sends up to 1,000 characters before the insertion point and 500 after it"
        return switch self {
        case .openRouter: "\(sent) to OpenRouter, which passes them to a company running your model. Neon Ink asks OpenRouter to skip companies that may store the text."
        case .claude: "\(sent) to Anthropic through Claude Code on this Mac."
        case .codex: "\(sent) to OpenAI through Codex on this Mac."
        }
    }
}

private extension SuggestionRouting {
    var title: String {
        switch self {
        case .balanced: "Balanced"
        case .speed: "Speed"
        }
    }

    var explanation: String {
        switch self {
        case .balanced: "OpenRouter weighs price, speed and reliability when it chooses a provider for this model."
        case .speed: "OpenRouter prefers providers that start answering soonest. They can cost more."
        }
    }
}

private extension SuggestionModel {
    var note: String? {
        if alwaysThinks { return "This model thinks before it answers, so suggestions may arrive too late to help." }
        guard let dollarsPerThousand else { return nil }
        if dollarsPerThousand == 0 { return "Free, with OpenRouter’s limits on requests." }
        return "About \(dollarsPerThousand.formatted(.currency(code: "USD").precision(.fractionLength(2...3)))) for 1,000 suggestions."
    }
}

private struct SuggestionModelPicker: View {
    let models: [SuggestionModel]
    let selected: String?
    let voice: Bool
    let choose: (SuggestionModel) -> Void
    @State private var query = ""

    private var recommended: [SuggestionModel] {
        SuggestionService.recommendedModels.compactMap { id in models.first { $0.id == id } }
    }

    private var matches: [SuggestionModel] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return models.filter { model in terms.allSatisfy { "\(model.name) \(model.id)".localizedStandardContains(String($0)) } }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search models", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(12)
            List {
                if query.isEmpty, !voice {
                    Section("Recommended for suggestions") { ForEach(recommended) { row($0) } }
                    Section("All models") { ForEach(matches) { row($0) } }
                } else {
                    ForEach(matches) { row($0) }
                }
            }
            .overlay {
                if matches.isEmpty { Text("No models found. Try another word.").foregroundStyle(.secondary) }
            }
        }
        .frame(width: 380, height: 420)
    }

    private func row(_ model: SuggestionModel) -> some View {
        Button { choose(model) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name)
                    if !voice, let note = model.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                }
                Spacer()
                if model.id == selected { Image(systemName: "checkmark").accessibilityLabel("Selected") }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
