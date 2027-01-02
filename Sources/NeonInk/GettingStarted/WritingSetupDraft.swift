import Foundation
import NeonInkCore
import NeonInkKit

extension SuggestionModel {
    /// Some catalog entries repeat the company name, as in “DeepSeek: DeepSeek Flash Latest”.
    var setupName: String {
        guard let separator = name.range(of: ": ") else { return name }
        let company = name[..<separator.lowerBound]
        let title = name[separator.upperBound...]
        return title.hasPrefix(company + " ") ? String(title) : name
    }
}

struct WritingSetupService {
    static let order: [SuggestionServiceKind] = [.codex, .claude, .openRouter]

    static func suggestedModel(_ kind: SuggestionServiceKind) -> String {
        switch kind {
        case .codex: "gpt-6-luna"
        case .claude: "sonnet"
        case .openRouter: "~deepseek/deepseek-flash-latest"
        }
    }

    enum Action: String {
        case choose = "Choose model…"
        case addKey = "Add key…"
        case setUp = "Set up…"
    }

    let detail: String
    let action: Action

    static func account(_ status: WritingAccountStatus, for kind: SuggestionServiceKind) -> Self {
        Self(detail: status.title, action: status.tools(kind).isEmpty ? .setUp : .choose)
    }

    @MainActor static func openRouter(hasKey: Bool, rejected: Bool, enteredKey: String) -> Self {
        if rejected { return Self(detail: "Key rejected", action: .setUp) }
        if hasKey { return Self(detail: "Key saved", action: .choose) }
        let key = enteredKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return Self(detail: "API key required", action: .addKey) }
        return Self(detail: "Key entered", action: SuggestionService.isValid(key) ? .choose : .addKey)
    }
}

struct WritingSetupDraft {
    var includeSample = false
    private(set) var voiceTools: Bool?
    private(set) var choices: [WritingFeature: WritingChoice] = [:]
    private(set) var key = ""
    private(set) var keyRevision: UUID?
    var hasRouter: Bool { choices.values.contains { $0.kind == .openRouter } }
    var settled: Bool {
        [SuggestionServiceKind.codex, .claude].allSatisfy { (accounts[$0] ?? .checking) != .checking }
    }

    var accounts: [SuggestionServiceKind: WritingAccountStatus] = [:]
    private(set) var checkID = UUID()
    private var lastAnnouncement: String?

    mutating func recheck(requested: Bool = false) {
        accounts = [:]
        checkID = UUID()
        if requested { lastAnnouncement = nil }
    }

    /// A slow result from before a sign-in must never replace the new account.
    mutating func receive(_ result: WritingAccountStatus, for kind: SuggestionServiceKind, check: UUID) -> String? {
        guard checkID == check else { return nil }
        accounts[kind] = result
        guard settled, accountSummary != lastAnnouncement else { return nil }
        lastAnnouncement = accountSummary
        return lastAnnouncement
    }

    var accountSummary: String {
        [SuggestionServiceKind.codex, .claude].map { kind in
            "\(kind.title) · \((accounts[kind] ?? .checking).title)"
        }.joined(separator: ". ")
    }

    var summary: String {
        guard settled else { return "Checking sign-in… You can skip this step anytime." }
        let ready = [SuggestionServiceKind.codex, .claude].filter { !tools($0).isEmpty }
        if !ready.isEmpty {
            return "You’re signed in to " + ready.map(\.title).joined(separator: " and ") + ". Choose a default model for each tool you’d like to use."
        }
        if accounts[.codex] == .unsupported { return "You’re signed in to Codex, but no supported models are available. Try updating Codex." }
        return "Choose a default model for each tool you’d like to use. You can also set this up later in Settings → Writing."
    }

    var action: String {
        choices.isEmpty ? "Continue without models" : "Save and continue"
    }

    func tools(_ kind: SuggestionServiceKind) -> [String] {
        accounts[kind]?.tools(kind) ?? []
    }

    func available(_ choice: WritingChoice) -> Bool {
        if choice.kind == .openRouter { return choice.model != nil }
        return choice.tool.map(tools(choice.kind).contains) ?? false
    }

    /// Wait for both checks so the faster account doesn't win. A suggestion
    /// belongs to the open sheet and never opts this or another tool in.
    @MainActor
    func suggestedService(in service: SuggestionService) -> SuggestionServiceKind? {
        guard settled else { return nil }
        return WritingSetupService.order.first { kind in
            if kind == .openRouter {
                guard !service.changingKey, keyRevision == nil || keyRevision == service.keyRevision else { return false }
                return WritingSetupService.openRouter(hasKey: service.hasKey, rejected: service.keyRejected, enteredKey: key).action == .choose
            }
            return tools(kind).contains(WritingSetupService.suggestedModel(kind))
        }
    }

    /// A missing selection can be suggested. A missing *model* in an explicit
    /// selection must be replaced by the person who chose it.
    func modelChoice(for kind: SuggestionServiceKind, selected: WritingChoice?, catalog: [SuggestionModel] = []) -> WritingChoice {
        let suggested = WritingSetupService.suggestedModel(kind)
        var choice = selected ?? WritingChoice(kind: kind)
        if kind == .openRouter {
            let id = selected == nil ? suggested : selected?.model?.id
            choice.model = catalog.first { $0.id == id }
        } else if selected == nil {
            choice.tool = tools(kind).first { $0 == suggested }
        }
        return choice
    }

    mutating func stage(_ choice: WritingChoice?, for feature: WritingFeature, key: String = "", keyRevision: UUID? = nil, voiceTools: Bool? = nil) {
        choices[feature] = choice
        if feature == .voice { self.voiceTools = choice == nil ? nil : voiceTools }
        if choice?.kind == .openRouter {
            self.key = key
            if self.keyRevision == nil { self.keyRevision = keyRevision }
        }
        if !hasRouter {
            self.key = ""
            self.keyRevision = nil
        }
    }

    mutating func clearRouter() {
        for (feature, choice) in choices where choice.kind == .openRouter { stage(nil, for: feature) }
    }

    @MainActor
    func configured(_ feature: WritingFeature, in service: SuggestionService, library: LibraryRecord) -> WritingChoice? {
        switch feature {
        case .utility: service.utilityConfiguration?.libraryIDs.contains(library.id) == true ? service.utilityChoice : nil
        case .autocomplete: service.isEnabled(for: library.id) ? service.autocomplete : nil
        case .voice: service.voiceEnabled ? service.voiceChoice : nil
        }
    }

    @MainActor
    func save(to service: SuggestionService, library: LibraryRecord) async throws {
        guard choices.values.allSatisfy(available) else { throw SuggestionError.model }
        for (feature, choice) in choices {
            if let current = configured(feature, in: service, library: library), current != choice {
                throw SuggestionService.SetupError.sharedSettings
            }
        }
        try await service.saveSetup(for: library, utility: choices[.utility], completion: choices[.autocomplete],
                                    voice: choices[.voice], newKey: key.isEmpty ? nil : key, voiceTools: voiceTools, expectedKeyRevision: keyRevision)
    }
}
