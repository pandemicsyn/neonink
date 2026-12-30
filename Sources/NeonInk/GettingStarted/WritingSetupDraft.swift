import Foundation
import NeonInkCore
import NeonInkKit

struct WritingSetupService {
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
    private(set) var choices: [WritingFeature: WritingChoice] = [:]
    private(set) var key = ""
    private(set) var keyRevision: UUID?
    var hasRouter: Bool { choices.values.contains { $0.kind == .openRouter } }
    var settled: Bool {
        [SuggestionServiceKind.codex, .claude].allSatisfy { (accounts[$0] ?? .checking) != .checking }
    }

    private var lastChoice: WritingChoice?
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
        choices.isEmpty ? "Open without models" : "Save and open library"
    }

    func tools(_ kind: SuggestionServiceKind) -> [String] {
        accounts[kind]?.tools(kind) ?? []
    }

    func available(_ choice: WritingChoice) -> Bool {
        if choice.kind == .openRouter { return choice.model != nil }
        return choice.tool.map(tools(choice.kind).contains) ?? false
    }

    func suggestion(for feature: WritingFeature, savedKey: Bool) -> WritingChoice? {
        if let selected = choices[feature] { return selected }
        guard settled else { return nil }
        if let lastChoice, available(lastChoice) { return lastChoice }
        let ready = [SuggestionServiceKind.codex, .claude].filter { !tools($0).isEmpty }
        guard ready.count + (savedKey ? 1 : 0) == 1 else { return nil }
        guard let kind = ready.first else { return WritingChoice(kind: .openRouter) }
        return WritingChoice(kind: kind, tool: tools(kind).first)
    }

    mutating func stage(_ choice: WritingChoice?, for feature: WritingFeature, key: String = "", keyRevision: UUID? = nil) {
        choices[feature] = choice
        if let choice {
            lastChoice = choice
            if choice.kind == .openRouter {
                self.key = key
                if self.keyRevision == nil { self.keyRevision = keyRevision }
            }
        } else if let lastChoice, !choices.values.contains(lastChoice) {
            self.lastChoice = choices[.utility] ?? choices[.autocomplete] ?? choices[.voice]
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
                                    voice: choices[.voice], newKey: key.isEmpty ? nil : key, expectedKeyRevision: keyRevision)
    }
}
