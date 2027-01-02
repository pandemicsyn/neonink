import NeonInkCore
import NeonInkKit

@MainActor
struct VoiceWriter {
    var serviceID: String?
    var tools = false
    var agentSubmitted: () -> Bool = { false }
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
        let grant = utilityConfiguration
        let preference = service.voiceUsesTools
        let native = preference && choice.kind == .openRouter && grant?.choice.kind == .openRouter && allowsUtility(for: document)
        let tools = choice.kind == .openRouter ? native : preference
        let root = native ? RouterLibrary(self, document.libraryID) : nil
        let scope = tools && !native ? AgentScope(self) : nil
        if tools, !native, scope?.context(self) != document {
            showBanner("Share this note’s library in Settings → Agents or turn off agent tools in Write by Voice.", kind: .warning)
            return nil
        }
        let recipient = choice.recipient + (tools ? " with agent tools" : "")
        let permitted: @MainActor () -> Bool = { [weak self] in
            guard let self, let library = library(for: document.libraryID), !library.isSample, !offlineLibraryIDs.contains(document.libraryID),
                  !SearchExclusions.isExcluded(relativePath: document.relativePath, in: library) else { return false }
            if native, grant != utilityConfiguration || !allowsUtility(for: document) || root == nil || root != RouterLibrary(self, document.libraryID) || currentDocumentID != document { return false }
            return service.voiceChoice == choice && service.voiceEnabled && service.voiceUsesTools == preference &&
                (!tools || native || (AgentScope(self) == scope && scope?.context(self) == document))
        }
        guard permitted() else {
            showBanner("Voice editing is unavailable for excluded or offline notes.", kind: .warning)
            return nil
        }
        let serviceID = choice.model?.id ?? choice.tool
        var submitted = false
        return VoiceWriter(serviceID: serviceID, tools: tools, agentSubmitted: { submitted }, recipient: recipient) { request, current in
            if native {
                let agent = try RouterNoteAgent(store: self, choice: choice, libraries: [document.libraryID], document: document)
                return try await service.voiceEdit(request, for: document.libraryID, agent: agent) { current() && permitted() }
            }
            let connection = try scope.map { try AgentConnection(choice: choice, port: $0.port, document: document) }
            connection?.submitted = { submitted = true }
            defer {
                if let paths = connection?.saves.paths, !paths.isEmpty {
                    self.showBanner("Saved changes to " + paths.joined(separator: ", "))
                }
            }
            return try await service.voiceEdit(request, for: document.libraryID, agent: connection) { current() && permitted() }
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
