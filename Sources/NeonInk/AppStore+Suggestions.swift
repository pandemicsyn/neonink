import AppKit
import NeonInkCore
import NeonInkKit

extension AppStore {
    func makeSuggestionService() -> SuggestionService {
        let file = persistence.fileURL
        let service = SuggestionService(
            stateURL: file, keys: APIKeychain(service: "com.neonink.suggestions.openrouter", label: "Neon Ink OpenRouter API key", file: file),
            external: [.claude: ClaudeCodeSuggestions(), .codex: CodexSuggestions()],
            registeredRoot: { [weak self] id in self?.personalLibraries.first { $0.id == id }?.rootIdentity },
            liveRoot: { [weak self] id in
                guard let self, let library = library(for: id), !library.isSample, !offlineLibraryIDs.contains(id),
                      let live = LibraryRootIdentity.capture(at: library.rootURL),
                      library.rootIdentity?.matches(live) != false else { return nil }
                return live
            },
            isWord: { NSSpellChecker.shared.checkSpelling(of: $0, startingAt: 0).length == 0 }
        )
        for model in WritingChoice.options(.claude).dropFirst() { service.alternateTools[model] = ClaudeCodeSuggestions(model: model) }
        for model in WritingChoice.options(.codex).dropFirst() { service.alternateTools[model] = CodexSuggestions(model: model) }
        service.usage = usage
        return service
    }

    /// Excluded notes never leave the Mac, even in a library with suggestions turned on.
    private func allowsSuggestions(for id: DocumentID) -> Bool {
        guard let library = library(for: id.libraryID), !library.isSample, !offlineLibraryIDs.contains(id.libraryID) else { return false }
        return !SearchExclusions.isExcluded(relativePath: id.relativePath, in: library) && suggestionService.isEnabled(for: id.libraryID)
    }

    func suggestionSource(for id: DocumentID?) -> EditorSuggestionSource? {
        guard let id else { return nil }
        return suggestionSource(in: id.libraryID) { [weak self] in self?.allowsSuggestions(for: id) == true }
    }

    /// Checks the name a draft would be saved with, in a folder that’s still the one chosen.
    /// That name can change until Neon Ink has seen which names the folder already uses.
    func suggestionSource(for draft: NoteDraft) -> EditorSuggestionSource? {
        guard let id = draft.buffer.location?.library.id else { return nil }
        return suggestionSource(in: id) { [weak self, weak draft] in
            guard let self, let draft, !draft.disconnected, draft.accessError == nil, !draft.buffer.requiresChoice,
                  draft.probe == nil, draft.buffer.parent != nil, let location = draft.buffer.location,
                  location.library.id == id, let current = library(for: id), location.matches(current) else { return false }
            return allowsSuggestions(for: DocumentID(libraryID: id, relativePath: (location.directory as NSString).appendingPathComponent(draft.filename)))
        }
    }

    private func suggestionSource(in library: UUID, allowed: @escaping @MainActor () -> Bool) -> EditorSuggestionSource? {
        guard allowed() else { return nil }
        let service = suggestionService
        return EditorSuggestionSource(usage: usage, id: library, prepare: { if allowed() { service.prepare(for: library) } },
                                      suggest: { await service.suggest($0, for: library, noteAllowed: allowed) })
    }
}

extension AppStore {
    var utilityConfiguration: UtilityConfiguration? { suggestionService.utilityConfiguration }

    private func utilityIncludes(_ id: DocumentID) -> Bool {
        guard let library = library(for: id.libraryID), library.pendingReviewReset == nil,
              !id.relativePath.isEmpty, !id.relativePath.hasPrefix("/"), !id.relativePath.contains("\0") else { return false }
        return !SearchExclusions.isExcluded(relativePath: id.relativePath, in: library)
    }

    func allowsUtility(for id: DocumentID) -> Bool {
        utilityIncludes(id) && suggestionService.allowsUtility(in: id.libraryID)
    }

    /// Check the sources again after Keychain access or helper startup, and before showing the reply.
    func runUtility(_ request: UtilityRequest, configuration: UtilityConfiguration, documents: Set<DocumentID>,
                    libraries: Set<UUID> = [], stillCurrent: @escaping @MainActor () -> Bool) async throws -> String {
        if case .ask = request, documents.isEmpty { throw UtilityRequest.Failure.access }
        guard documents.allSatisfy(utilityIncludes) else { throw UtilityRequest.Failure.access }
        return try await suggestionService.runUtility(request, configuration: configuration, libraries: libraries.union(documents.map(\.libraryID))) { [weak self] in
            guard let self else { return false }
            return documents.allSatisfy(utilityIncludes) && stillCurrent()
        }
    }
}
