import NeonInkCore
import NeonInkKit
import SwiftUI

struct SuggestionSettingsView: View {
    let store: AppStore
    @State private var key = ""
    @State private var instructions: String?
    @State private var message: String?
    @State private var choosingModel = false
    @State private var testing = false
    @State private var testResult: String?

    private var service: SuggestionService { store.suggestionService }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Suggestions").font(.title2.bold())
                detail("Pause while writing to see the next few words in gray. Press Tab to insert them or Escape to dismiss them. Your note changes only when you press Tab.")
                if let message {
                    Text(message).foregroundStyle(.red)
                }
                card("Service") {
                    Picker("Get suggestions from", selection: Binding(get: { service.kind }, set: { kind in
                        perform { try await service.setKind(kind) }
                    })) {
                        Text("Off").tag(SuggestionServiceKind?.none)
                        ForEach(SuggestionServiceKind.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                    }
                    .fixedSize()
                    .accessibilityIdentifier("settings.suggestions.service")
                    if let kind = service.kind {
                        detail(kind.disclosure)
                    }
                }
                if service.kind == .openRouter {
                    keyCard
                    if service.hasKey { modelCard }
                }
                voicePromptCard
                if service.isReady {
                    connectionCard
                    librariesCard
                }
            }.padding(24)
        }
        .task(id: service.kind == .openRouter && service.hasKey) {
            if service.kind == .openRouter, service.hasKey, service.models.isEmpty { loadModels() }
        }
        .onChange(of: service.model) { testResult = nil }
        .onChange(of: service.routing) { testResult = nil }
        .onChange(of: service.kind) { testResult = nil }
        .onDisappear { key = "" }
    }

    private var voicePromptCard: some View {
        card("Edit by Voice") {
            Toggle("Enable Edit by Voice (⌃⇧E)", isOn: Binding(get: { service.voiceEnabled }, set: { enabled in
                do {
                    try service.setVoiceEnabled(enabled)
                    message = nil
                } catch { message = error.localizedDescription }
            }))
            .disabled(!service.isReady)
            if let kind = service.kind, service.isReady {
                detail("When you stop recording a voice edit, Neon Ink sends the transcript, full note and cursor position to \(kind.voiceRecipient(model: service.model)). Audio stays on this Mac. Changes apply immediately. Undo with ⌘Z.")
            } else {
                detail("Set up a writing service above to enable voice editing. Ordinary dictation stays on this Mac.")
            }
            Text("System prompt").fontWeight(.medium)
            TextEditor(text: Binding(get: { instructions ?? service.voiceInstructions }, set: { instructions = $0 }))
                .font(.body).frame(height: 96).padding(6)
                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("Voice editing system prompt")
            HStack {
                Button("Restore Default") { saveInstructions("") }
                    .disabled(instructions == nil && service.voiceInstructions == VoiceEdit.defaultInstructions)
                Spacer()
                Button("Save Prompt") { if let instructions { saveInstructions(instructions) } }
                    .disabled(instructions == nil || instructions == service.voiceInstructions)
            }
        }
    }

    private func saveInstructions(_ value: String) {
        do {
            try service.setVoiceInstructions(value)
            instructions = nil
            message = nil
        } catch { message = error.localizedDescription }
    }

    private var keyCard: some View {
        card("OpenRouter API key") {
            if service.hasKey {
                HStack {
                    Label(service.changingKey ? "Updating Keychain…" : "Saved in Keychain", systemImage: "key")
                    Spacer()
                    Button("Remove Key", role: .destructive) { changeKey(nil) }
                }
            } else {
                HStack {
                    SecureField("Paste your OpenRouter API key", text: $key)
                        .onSubmit { if !key.isEmpty { changeKey(key) } }
                    Button("Save in Keychain") { changeKey(key) }.disabled(key.isEmpty)
                }
                detail("OpenRouter charges your account for each request, even if you don’t use the suggestion. You can set a spending limit on the key.")
                Link("Get a key from OpenRouter", destination: URL(string: "https://openrouter.ai/settings/keys")!)
            }
        }.disabled(service.changingKey)
    }

    private var modelCard: some View {
        card("Model") {
            HStack {
                if let model = service.model {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.name).fontWeight(.medium)
                        if let note = model.note { detail(note) }
                    }
                } else {
                    Text(service.loadingModels ? "Loading models…" : "No model chosen").foregroundStyle(.secondary)
                }
                Spacer()
                if service.models.isEmpty, !service.loadingModels {
                    Button("Load Models") { loadModels() }
                } else {
                    Button("Choose Model…") { choosingModel = true }
                        .disabled(service.models.isEmpty)
                        .popover(isPresented: $choosingModel, arrowEdge: .bottom) {
                            SuggestionModelPicker(models: service.models, selected: service.model?.id) { model in
                                choosingModel = false
                                perform { try service.setModel(model) }
                            }
                        }
                }
            }
            Picker("Prioritize", selection: Binding(get: { service.routing }, set: { routing in
                perform { try service.setRouting(routing) }
            })) {
                ForEach(SuggestionRouting.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier("settings.suggestions.routing")
            detail(service.routing.explanation)
        }
    }

    private var connectionCard: some View {
        card("Connection") {
            HStack {
                if let problem = service.problem {
                    Label(problem.localizedDescription, systemImage: "exclamationmark.triangle")
                } else {
                    Text(testResult ?? "Send a sample sentence to check that suggestions work.").foregroundStyle(.secondary)
                }
                Spacer()
                Button(testing ? "Testing…" : "Test") { test() }.disabled(testing)
            }
        }
    }

    private var librariesCard: some View {
        card("Libraries") {
            detail("Choose where to use suggestions. New libraries start with them off. Text from notes you exclude from a library is never sent.")
            ForEach(store.libraries) { library in
                Toggle(isOn: Binding(get: { service.isOn(for: library.id) }, set: { value in
                    perform { try service.setOn(value, for: library.id) }
                })) {
                    VStack(alignment: .leading) {
                        Text("Suggest text in \(library.displayName)").fontWeight(.medium)
                        detail(library.rootPath)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .disabled(store.offlineLibraryIDs.contains(library.id) && !service.isOn(for: library.id))
                if library.id != store.libraries.last?.id { Divider() }
            }
        }
    }

    private func card(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
                message = nil
            } catch { message = error.localizedDescription }
        }
    }

    private func changeKey(_ value: String?) {
        key = ""
        perform { try await service.replaceKey(with: value) }
    }

    private func loadModels() {
        Task {
            do {
                try await service.loadModels()
                message = nil
            } catch { message = "Neon Ink couldn’t load the list of models. Check your connection, then choose Load Models." }
        }
    }

    private func test() {
        testing = true
        testResult = nil
        Task {
            let start = ContinuousClock.now
            do {
                try await service.test()
                let seconds = Double((ContinuousClock.now - start) / .milliseconds(1)) / 1000
                testResult = "Working. The test took \(seconds.formatted(.number.precision(.fractionLength(1)))) seconds."
            } catch {} // The service keeps the problem and shows it here.
            testing = false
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
        case .claude: "\(sent) to Anthropic through Claude Code on this Mac. It uses the account you’re signed in with there, so suggestions count toward your plan’s limits."
        case .codex: "\(sent) to OpenAI through Codex on this Mac. It uses the ChatGPT account you’re signed in with there, so suggestions count toward your plan’s limits."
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
                if query.isEmpty {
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
                    if let note = model.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                }
                Spacer()
                if model.id == selected { Image(systemName: "checkmark").accessibilityLabel("Selected") }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}
