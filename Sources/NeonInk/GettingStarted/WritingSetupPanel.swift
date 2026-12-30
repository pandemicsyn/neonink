import NeonInkCore
import NeonInkKit
import SwiftUI

struct WritingSetupPanel: View {
    let feature: WritingFeature
    let library: LibraryRecord
    let service: SuggestionService
    @Binding var draft: WritingSetupDraft
    let retry: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var choice: WritingChoice?
    @State private var key = ""
    @State private var catalog: [SuggestionModel] = []
    @State private var failed = false
    @State private var attempt = UUID()

    @State private var initialized = false
    @State private var keyRevision: UUID?
    @State private var loginFailure: String?
    @State private var showingHelp = false
    @State private var showingModels = false
    @State private var query = ""

    private var savedKey: Bool { service.hasKey && !service.keyRejected }
    private var kinds: [SuggestionServiceKind] { [.codex, .claude, .openRouter] }

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
        }
        .frame(width: 460)
        .frame(maxHeight: 430)
        .background(WritingSetupStyle.navy)
        .tint(WritingSetupStyle.mint)
        .onAppear {
            guard !initialized else { return }
            initialized = true
            keyRevision = draft.keyRevision ?? service.keyRevision
            choice = draft.suggestion(for: feature, savedKey: savedKey)
            key = draft.key
        }
        .onChange(of: service.keyRevision) { _, revision in
            // A key saved in Settings can be used immediately unless it would
            // silently change the account for another choice awaiting Save.
            guard !draft.hasRouter else { return }
            keyRevision = revision
            key = ""
        }
        .onChange(of: draft.settled) { _, settled in
            if settled, choice == nil { choice = draft.suggestion(for: feature, savedKey: savedKey) }
        }
        .environment(\.colorScheme, .dark)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(feature.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Label(feature.isVoice ? "In any open note, across all libraries" : "Your library · \(library.displayName)",
                  systemImage: feature.isVoice ? "doc" : "folder")
                .foregroundStyle(.secondary).lineLimit(2).help(feature.isVoice ? "All libraries" : library.displayName)
            if let choice {
                field("Service") {
                    Picker("Service", selection: Binding(get: { choice.kind }, set: select)) {
                        ForEach(kinds, id: \.self) { kind in
                            Text("\(kind.title) · \(status(kind))").tag(kind)
                        }
                    }.labelsHidden()
                }
                if choice.kind == .openRouter {
                    router
                } else {
                    account(choice.kind)
                }
                if draft.available(choice) { disclosure(choice) }
            } else {
                Text("Choose a service").font(.headline)
                VStack(spacing: 0) {
                    ForEach(kinds, id: \.self) { kind in
                        Divider()
                        Button {
                            select(kind)
                        } label: {
                            HStack {
                                Text(kind.title).fontWeight(.medium)
                                Spacer()
                                Text(status(kind)).foregroundStyle(.secondary)
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 12).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            DisclosureGroup("Help me choose", isExpanded: $showingHelp) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Autocomplete works best with a fast model that can keep up as you type.")
                    Text("A smaller model can answer a short question or rewrite a sentence.")
                    Text("For Write by Voice, choose a model that can work with the whole note.")
                    Text("Change models anytime in Settings → Writing.")
                }.foregroundStyle(.secondary).padding(.top, 6)
            }
            HStack {
                if draft.choices[feature] != nil {
                    Button("Clear choice") {
                        draft.stage(nil, for: feature)
                        dismiss()
                    }.buttonStyle(.link)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let choice, canUse(choice) {
                    Button {
                        draft.stage(choice, for: feature, key: savedKey ? "" : key, keyRevision: keyRevision)
                        dismiss()
                    } label: { WritingSetupStyle.action("Use model") }
                        .buttonStyle(.plain).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func field(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        HStack {
            Text(title).frame(width: 54, alignment: .trailing).accessibilityHidden(true)
            control().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func select(_ kind: SuggestionServiceKind) {
        guard choice?.kind != kind else { return }
        loginFailure = nil
        choice = WritingChoice(kind: kind, tool: draft.tools(kind).first)
        if kind != .openRouter && draft.tools(kind).isEmpty { choice?.tool = nil }
    }

    private func canUse(_ choice: WritingChoice) -> Bool {
        guard draft.available(choice) else { return false }
        if choice.kind != .openRouter { return true }
        return service.keyRevision == keyRevision && (savedKey || (!service.hasKey && validKey))
            && catalog.contains { $0.id == choice.model?.id }
    }

    private var validKey: Bool {
        SuggestionService.isValid(key.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func status(_ kind: SuggestionServiceKind) -> String {
        if kind == .openRouter {
            if service.keyRejected { return "Key rejected" }
            if savedKey { return "Key saved" }
            return key.isEmpty ? "Add key" : "Key entered"
        }
        return (draft.accounts[kind] ?? .checking).title
    }

    @ViewBuilder private func account(_ kind: SuggestionServiceKind) -> some View {
        let status = draft.accounts[kind] ?? .checking
        switch status {
        case .ready:
            let tools = draft.tools(kind)
            if tools.isEmpty {
                Text("We couldn’t find a supported model. Check again or choose another service.")
            } else {
                field("Model") {
                    Picker("Model", selection: Binding(get: {
                        tools.first { $0 == choice?.tool }
                    }, set: { choice?.tool = $0 })) {
                        Text("Choose a model…").tag(String?.none)
                        ForEach(tools, id: \.self) { tool in
                            Text(WritingChoice(kind: kind, tool: tool).name).tag(Optional(tool))
                        }
                    }.labelsHidden()
                }
            }
        case .unsupported:
            Text("You’re signed in, but Codex didn’t list any supported models. Try updating Codex, then check again.")
        case .checking:
            Text("Checking sign-in…").foregroundStyle(.secondary)
        case .missing:
            Text("Install \(kind.title) on this Mac or choose another service.")
            Button("Install \(kind.title)…") { WritingAccountSetup.install(kind) }
        case .otherAccount, .signedOut:
            let account = kind == .codex ? "ChatGPT" : "Claude"
            Text(status == .otherAccount
                ? "\(kind.title) is using another account or billing method. Switch to your \(account) account in Terminal."
                : "Sign in with your \(account) account in Terminal, then return here.")
            Text("This changes the account \(kind.title) uses elsewhere on this Mac too.").foregroundStyle(.secondary)
            Button(status == .otherAccount ? "Switch account…" : "Sign in to \(kind.title)…") {
                loginFailure = nil
                WritingAccountSetup.signIn(kind) { message in
                    guard choice?.kind == kind else { return }
                    loginFailure = message
                    AccessibilityNotification.Announcement(message).post()
                }
            }
            if let loginFailure { Text(loginFailure).foregroundStyle(.orange).textSelection(.enabled) }
        case .unknown:
            Text("We couldn’t check whether you’re signed in to \(kind.title).")
        }
        if status != .checking && draft.tools(kind).isEmpty {
            Button("Check again", action: retry).buttonStyle(.link)
        }
    }

    @ViewBuilder private var router: some View {
        if keyRevision != service.keyRevision {
            Text("The key changed in Settings. Clear any OpenRouter choices and choose your models again.").foregroundStyle(.orange)
        } else if service.keyRejected {
            Text("OpenRouter rejected your key. Replace it in Settings → Writing or choose another service.")
        } else {
            if !savedKey {
                SecureField("OpenRouter API key", text: $key)
                if !key.isEmpty && !validKey {
                    Text("Check the key for spaces or missing characters.").foregroundStyle(.orange)
                } else {
                    Text("Saving stores this key in Keychain. Changing it here changes it for all your OpenRouter choices.").foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading) {
                if failed {
                    Button("Couldn’t load models. Try again") { attempt = UUID() }
                } else if catalog.isEmpty {
                    Text("Loading OpenRouter’s public model list…").foregroundStyle(.secondary)
                } else {
                    field("Model") {
                        Button {
                            query = ""
                            showingModels = true
                        } label: {
                            HStack {
                                Text(choice?.model?.name ?? "Choose a model…").lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                            }
                        }
                        .accessibilityLabel("Model, \(choice?.model?.name ?? "Choose a model")")
                        .popover(isPresented: $showingModels) { modelList }
                    }
                    if let model = choice?.model {
                        Text(model.setupPricing(autocomplete: feature == .autocomplete)).foregroundStyle(.secondary)
                    }
                }
            }
            .task(id: attempt) {
                guard catalog.isEmpty else { return }
                failed = false
                let models = try? await service.setupModels()
                guard !Task.isCancelled else { return }
                catalog = models ?? []
                failed = catalog.isEmpty
                guard !failed else {
                    AccessibilityNotification.Announcement("Couldn’t load OpenRouter models. Try again.").post()
                    return
                }
                if let id = choice?.model?.id { choice?.model = catalog.first { $0.id == id } }
            }
        }
    }

    private var modelList: some View {
        let terms = query.split(whereSeparator: \.isWhitespace)
        let matches = catalog.filter { model in
            terms.allSatisfy { "\(model.name) \(model.id)".localizedStandardContains(String($0)) }
        }
        return VStack {
            TextField("Search models", text: $query).textFieldStyle(.roundedBorder)
            List(matches) { model in
                Button {
                    choice?.model = model
                    showingModels = false
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.name)
                        Text(model.setupPricing(autocomplete: feature == .autocomplete)).font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            .overlay { if matches.isEmpty { Text("No models found. Try another word.") } }
        }.padding(12).frame(width: 360, height: 300)
    }

    private func disclosure(_ choice: WritingChoice) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if draft.choices[feature] == nil && draft.choices.values.contains(choice) {
                Text("You chose this model for another tool. You can change it here.").foregroundStyle(.secondary)
            }
            switch feature {
            case .utility:
                Text("You’ll review your request and the text you choose before sending them to \(choice.recipient).")
            case .autocomplete:
                Text(choice.kind.disclosure)
            case .voice:
                Text("When you finish speaking, Neon Ink sends your transcript, full note, selection, cursor position and instructions to \(choice.recipient). Audio stays on this Mac. Write by Voice becomes your default voice shortcut.")
            }
            switch choice.kind {
            case .openRouter: Text("You may be charged for each request, even if you cancel. Faster providers can cost more.")
            case .codex: Text("ChatGPT plan limits apply.")
            case .claude: Text("Claude plan limits apply.")
            }
        }
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
    }
}
