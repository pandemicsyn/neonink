import NeonInkCore
import NeonInkKit

@MainActor
struct VoiceWriter {
    var serviceID: String?
    let recipient: String
    let send: (VoiceEdit, @escaping @MainActor () -> Bool) async throws -> String
}

extension AppStore {
    var readingSample: Bool {
        guard let id = currentDocumentID else { return false }
        return library(for: id.libraryID)?.isSample == true
    }

    var writeByVoiceFirst: Bool { suggestionService.voiceEnabled && !readingSample }

    func voiceWriter(for document: DocumentID) -> VoiceWriter? {
        let service = suggestionService
        guard service.voiceEnabled, let choice = service.voiceChoice else {
            showBanner("Turn on Write by Voice in Settings → Writing first.", kind: .warning)
            return nil
        }
        guard library(for: document.libraryID)?.isSample != true else {
            showBanner("Choose Dictate on This Mac in Field Notes. Write by Voice works in your own libraries.", kind: .warning)
            return nil
        }
        let recipient = choice.recipient
        let permitted: @MainActor () -> Bool = { [weak self] in
            guard let self, let library = library(for: document.libraryID), !library.isSample, !offlineLibraryIDs.contains(document.libraryID),
                  !SearchExclusions.isExcluded(relativePath: document.relativePath, in: library) else { return false }
            return service.voiceChoice == choice && service.voiceEnabled
        }
        guard permitted() else {
            showBanner("Voice editing is unavailable for excluded or offline notes.", kind: .warning)
            return nil
        }
        let serviceID = choice.model?.id ?? choice.tool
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
