import NeonInkCore
import NeonInkKit

@MainActor
struct VoiceWriter {
    var serviceID: String?
    let recipient: String
    let send: (VoiceEdit, @escaping @MainActor () -> Bool) async throws -> String
}

extension SuggestionServiceKind {
    func voiceRecipient(model: SuggestionModel?) -> String {
        switch self {
        case .claude: "Anthropic via Claude Code (Haiku)"
        case .codex: "OpenAI via Codex (GPT-6 Luna)"
        case .openRouter: "OpenRouter and the provider of \(model?.name ?? "your model")"
        }
    }
}

extension AppStore {
    func voiceWriter(for document: DocumentID) -> VoiceWriter? {
        let service = suggestionService
        guard service.voiceEnabled, let kind = service.kind else {
            showBanner("Turn on Edit by Voice in Settings → Suggestions first.", kind: .warning)
            return nil
        }
        let model = service.model
        let recipient = kind.voiceRecipient(model: model)
        let permitted: @MainActor () -> Bool = { [weak self] in
            guard let self, let library = library(for: document.libraryID), !offlineLibraryIDs.contains(document.libraryID),
                  !SearchExclusions.isExcluded(relativePath: document.relativePath, in: library) else { return false }
            return service.kind == kind && (kind != .openRouter || service.model?.id == model?.id) && service.voiceEnabled
        }
        guard permitted() else {
            showBanner("Voice editing is unavailable for excluded or offline notes.", kind: .warning)
            return nil
        }
        let serviceID = kind == .openRouter ? model?.id : kind.rawValue
        return VoiceWriter(serviceID: serviceID, recipient: recipient) { request, current in
            try await service.voiceEdit(request, for: document.libraryID) { current() && permitted() }
        }
    }
}

extension SuggestionError {
    var voiceMessage: String {
        switch self {
        case .busy: "The service is busy. Try again in a moment."
        case .usageLimit(let service): "You’ve reached your usage limit in \(service)."
        case .unavailable: "Couldn’t reach the service. Check your connection and try again."
        case .noAnswer: "The service didn’t return an edit. Try again."
        default: localizedDescription
        }
    }
}
