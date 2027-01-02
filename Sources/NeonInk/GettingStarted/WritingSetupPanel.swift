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
    @State private var selectedService: SuggestionServiceKind?
    @State private var selections: [SuggestionServiceKind: WritingChoice] = [:]
    @State private var key = ""
    @State private var catalog: [SuggestionModel] = []
    @State private var failed = false
    @State private var attempt = UUID()

    @State private var initialized = false
    @State private var routerTools = true
    @State private var useTools = true
    @State private var keyRevision: UUID?
    @State private var showingHelp = false
    @State private var showingModels = false
    @State private var query = ""

    private var savedKey: Bool { service.hasKey && !service.keyRejected }
    private var suggestedService: SuggestionServiceKind? { draft.suggestedService(in: service) }

    private var choice: WritingChoice? {
        guard let kind = selectedService else { return nil }
        return draft.modelChoice(for: kind, selected: selections[kind], catalog: catalog)
    }

    var body: some View {
        VStack(spacing: 16) {
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }
            }
            actions
        }
        .padding(24)
        .frame(width: 460)
        .frame(maxHeight: 520)
        .background(WritingSetupStyle.navy)
        .tint(WritingSetupStyle.mint)
        .onAppear {
            guard !initialized else { return }
            initialized = true
            useTools = draft.choices[.voice]?.kind == .openRouter ? service.voiceToolsPreference : draft.voiceTools ?? service.voiceToolsPreference
            routerTools = draft.choices[.voice]?.kind == .openRouter ? draft.voiceTools ?? service.routerToolsPreference : service.routerToolsPreference
            keyRevision = draft.keyRevision ?? service.keyRevision
            if let staged = draft.choices[feature] {
                selections[staged.kind] = staged
                selectedService = staged.kind
            } else {
                selectedService = suggestedService
            }
            key = draft.key
        }
        .onChange(of: service.keyRevision) { _, revision in
            // A key saved in Settings can be used immediately unless it would
            // silently change the account for another choice awaiting Save.
            guard !draft.hasRouter else { return }
            keyRevision = revision
            key = ""
        }
        .onChange(of: suggestedService) { _, suggestion in
            if selectedService == nil { selectedService = suggestion }
        }
        .environment(\.colorScheme, .dark)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                Text(feature.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text(feature.setupPurpose).foregroundStyle(.secondary)
            }
            Label(feature.isVoice ? "In your own libraries" : "Your library · \(library.displayName)",
                  systemImage: feature.isVoice ? "doc" : "folder")
                .foregroundStyle(.secondary).lineLimit(2).help(feature.isVoice ? "Your own libraries" : library.displayName)
            if let choice {
                field("Service") {
                    Picker("Service", selection: Binding(get: { choice.kind }, set: { selectedService = $0 })) {
                        ForEach(WritingSetupService.order, id: \.self) { kind in
                            Text("\(kind.title) · \(option(kind).detail)").tag(kind)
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
                    ForEach(WritingSetupService.order, id: \.self) { kind in
                        Divider()
                        serviceRow(kind)
                    }
                }
            }
            DisclosureGroup("Help me choose", isExpanded: $showingHelp) {
                VStack(alignment: .leading, spacing: 6) {
                    switch feature {
                    case .autocomplete: Text("Choose a fast model that can keep up as you type.")
                    case .utility: Text("Ask My Notes needs a model with tool support. All three services can rewrite text.")
                    case .voice: Text("Choose a model that can work with your whole note.")
                    }
                    Text("Change models anytime in Settings → Writing.")
                }.foregroundStyle(.secondary).padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        HStack {
            if draft.choices[feature] != nil {
                Button("Clear choice") {
                    draft.stage(nil, for: feature)
                    dismiss()
                }.buttonStyle(.link)
            }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            if let choice {
                Button {
                    draft.stage(choice, for: feature, key: savedKey ? "" : key, keyRevision: keyRevision, voiceTools: choice.kind == .openRouter ? routerTools : useTools)
                    dismiss()
                } label: { WritingSetupStyle.action("Use model") }
                    .buttonStyle(.plain).keyboardShortcut(.defaultAction)
                    .disabled(!canUse(choice))
            }
        }
    }

    private func serviceRow(_ kind: SuggestionServiceKind) -> some View {
        let service = option(kind)
        let ready = service.action == .choose
        return Button { selectedService = kind } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(kind.title).fontWeight(.medium)
                    Text(service.detail).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Text(service.action.rawValue).fontWeight(.medium).fixedSize()
                    .foregroundStyle(ready ? WritingSetupStyle.mint : .white)
                    .padding(.horizontal, 11).padding(.vertical, 7)
                    .background(ready ? WritingSetupStyle.mint.opacity(0.11) : .white.opacity(0.075),
                                in: .rect(cornerRadius: 7))
            }
            .padding(.vertical, 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(kind.title), \(service.detail), \(service.action.rawValue)")
    }

    private func field(_ title: String, @ViewBuilder control: () -> some View) -> some View {
        HStack {
            Text(title).frame(width: 54, alignment: .trailing).accessibilityHidden(true)
            control().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func modelField(@ViewBuilder control: () -> some View) -> some View {
        field("Model") {
            HStack {
                control()
                if let choice, draft.available(choice), (choice.tool ?? choice.model?.id) == WritingSetupService.suggestedModel(choice.kind) {
                    Text("Suggested").font(.callout).foregroundStyle(WritingSetupStyle.mint).fixedSize()
                }
            }
        }
    }

    private func canUse(_ choice: WritingChoice) -> Bool {
        guard draft.available(choice) else { return false }
        if choice.kind != .openRouter { return true }
        return !service.changingKey && !service.keyRejected && service.keyRevision == keyRevision && (savedKey || (!service.hasKey && validKey))
            && catalog.contains { $0.id == choice.model?.id }
    }

    private var validKey: Bool {
        SuggestionService.isValid(key.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func option(_ kind: SuggestionServiceKind) -> WritingSetupService {
        if kind == .openRouter {
            return .openRouter(hasKey: service.hasKey, rejected: service.keyRejected, enteredKey: key)
        }
        return .account(draft.accounts[kind] ?? .checking, for: kind)
    }

    @ViewBuilder private func account(_ kind: SuggestionServiceKind) -> some View {
        let status = draft.accounts[kind] ?? .checking
        let models = status.tools(kind)
        if models.isEmpty {
            WritingAccountHelp(kind: kind, status: status, retry: retry).id(kind)
        } else {
            modelField {
                WritingModelPicker(kind: kind, models: models, choice: Binding(get: { choice }, set: { selections[kind] = $0 }))
            }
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
                    Text("Saving adds this key to Keychain for all your OpenRouter tools.").foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading) {
                if failed {
                    Button("Couldn’t load models. Try again") { attempt = UUID() }
                } else if catalog.isEmpty {
                    Text("Loading OpenRouter’s public model list…").foregroundStyle(.secondary)
                } else {
                    modelField {
                        Button {
                            query = ""
                            showingModels = true
                        } label: {
                            HStack {
                                Text(choice?.model?.setupName ?? "Choose a model…").lineLimit(1).help(choice?.model?.name ?? "Choose a model")
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                            }
                        }
                        .accessibilityLabel("Model, \(choice?.model?.setupName ?? "Choose a model")")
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
                    selections[.openRouter] = WritingChoice(kind: .openRouter, model: model)
                    showingModels = false
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.setupName)
                        Text(model.setupPricing(autocomplete: feature == .autocomplete)).font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            .overlay { if matches.isEmpty { Text("No models found. Try another word.") } }
        }.padding(12).frame(width: 360, height: 300)
    }

    private func disclosure(_ choice: WritingChoice) -> some View {
        let recipient = choice.kind == .openRouter ? "OpenRouter and your model’s provider" : choice.recipient
        return VStack(alignment: .leading, spacing: 9) {
            switch feature {
            case .utility:
                Text(choice.kind == .openRouter
                    ? "Ask My Notes lets a model with tool support search and read this library. Your question and retrieved notes go to \(recipient). Rewrites send selected text."
                    : "When you ask a question, \(recipient) can search and read notes in libraries you also share in Agents. Rewrites send the text you review.")
            case .autocomplete:
                Text(choice.kind.disclosure)
            case .voice:
                if choice.kind == .openRouter {
                    RouterVoiceSettings(choice: choice, enabled: $routerTools)
                } else {
                    VoiceToolSettings(useTools: $useTools)
                }
                Text("When you finish speaking, Neon Ink sends your transcript, full note, selection, cursor position and instructions to \(recipient). Audio stays on this Mac. Write by Voice becomes your default voice shortcut.")
            }
            switch choice.kind {
            case .openRouter: Text("Prices can vary. You may still pay for requests you cancel.")
            case .codex: Text("ChatGPT plan limits apply.")
            case .claude: Text("Claude plan limits apply.")
            }
        }
        .lineSpacing(2)
        .fixedSize(horizontal: false, vertical: true)
    }
}
