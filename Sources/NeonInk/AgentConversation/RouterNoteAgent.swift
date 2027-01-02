import Foundation
import NeonInkCore
import NeonInkKit
import NoteAgent

/// Ignore navigation state, but never carry history to another folder or across exclusion changes.
struct RouterLibrary: Equatable {
    let root: String
    let identity: LibraryRootIdentity?
    let exclusions: [String]

    @MainActor init?(_ store: AppStore, _ id: UUID) {
        guard let library = store.library(for: id), !library.isSample, !store.offlineLibraryIDs.contains(id),
              library.pendingReviewReset == nil, library.pendingCollectionIndex == nil else { return nil }
        root = library.rootPath
        identity = library.rootIdentity
        exclusions = library.exclusions
    }
}

@MainActor
final class RouterNoteAgent: VoiceEditProvider {
    private let host: RouterLibraryHost
    private let choice: WritingChoice
    private let document: DocumentID?
    private var conversation: Conversation?

    init(store: AppStore, choice: WritingChoice, libraries: Set<UUID>, document: DocumentID? = nil) throws {
        guard choice.kind == .openRouter, choice.model?.supportsTools != false else { throw SuggestionError.model }
        self.choice = choice
        self.document = document
        host = try RouterLibraryHost(store, libraries)
    }

    func edit(_ prompt: String, system: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard let document, var fields = try JSONSerialization.jsonObject(with: Data(prompt.utf8)) as? [String: Any] else {
            throw VoiceEdit.Failure.invalid
        }
        fields["activeDocument"] = document.relativePath
        fields["activeLibraryID"] = document.libraryID.uuidString
        let input = try String(decoding: JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        let result = try await turn(input, system: system, allowed: allowed)
        guard !VoiceEdit.completedElsewhere(result) else { throw VoiceEdit.Failure.invalid }
        return result
    }

    func turn(_ input: String, system: String, allowed: @escaping @MainActor () -> Bool,
              progress: @escaping @MainActor (String) -> Void = { _ in }) async throws -> String {
        guard let model = choice.model else { throw SuggestionError.model }
        host.allowed = allowed
        host.progress = progress
        defer { host.allowed = { false }; host.progress = { _ in } }
        if conversation == nil {
            let client = OpenRouter(model: model.id, preferSpeed: choice.routing == .speed) { [host, choice, voice = document != nil] body in
                try await host.exchange(body, choice: choice, voice: voice)
            }
            conversation = try Conversation(client: client, host: host, libraries: host.names, instructions: system)
        }
        guard let conversation else { throw SuggestionError.unavailable }
        do {
            return try await conversation.send(input, structured: true).text
        } catch AgentError.budgetExceeded {
            throw Failure.limit
        } catch AgentError.invalidResponse {
            throw Failure.incomplete
        }
    }

    enum Failure: LocalizedError {
        case limit, incomplete
        var errorDescription: String? {
            switch self {
            case .limit: "This request reached the conversation limit. Start a new conversation or try a shorter request."
            case .incomplete: "The model didn’t finish its answer. Try a shorter request or another model."
            }
        }
    }
}

@MainActor
private final class RouterLibraryHost: NoteLibrary {
    weak var store: AppStore?
    let revision: UUID
    let names: [UUID: String]
    let roots: [UUID: RouterLibrary]
    var allowed: @MainActor () -> Bool = { false }
    var progress: @MainActor (String) -> Void = { _ in }

    init(_ store: AppStore, _ ids: Set<UUID>) throws {
        self.store = store
        revision = store.suggestionService.keyRevision
        names = Dictionary(uniqueKeysWithValues: ids.map { ($0, store.libraryLabel(for: $0)) })
        roots = try Dictionary(uniqueKeysWithValues: ids.map { id in
            guard let root = RouterLibrary(store, id) else { throw AgentError.denied }
            return (id, root)
        })
    }

    private var valid: Bool {
        guard let store, allowed(), revision == store.suggestionService.keyRevision else { return false }
        return roots.allSatisfy { RouterLibrary(store, $0.key) == $0.value }
    }

    func checkAccess() async throws {
        try Task.checkCancellation()
        guard valid else { throw AgentError.denied }
    }

    func exchange(_ data: Data, choice: WritingChoice, voice: Bool) async throws -> Data {
        guard let store else { throw AgentError.denied }
        return try await store.suggestionService.agentExchange(data, choice: choice, revision: revision, voice: voice) { [weak self] in
            self?.valid == true
        }
    }

    private func library(_ id: DocumentID) -> LibraryRecord? {
        guard let store, roots[id.libraryID] != nil, id.format == .markdown, let library = store.library(for: id.libraryID),
              !SearchExclusions.isExcluded(relativePath: id.relativePath, in: library),
              let item = store.latestSnapshotsByLibrary[id.libraryID]?.documents[id], !item.item.isCloudOnly else { return nil }
        return library
    }

    func search(_ query: String, in id: UUID) async throws -> [Match] {
        try await checkAccess()
        progress("search")
        guard let store, roots[id] != nil, let record = store.library(for: id),
              let index = await store.searchCoordinator.currentIndex() else { throw AgentError.denied }
        let terms = AskExcerpt.terms(query)
        let hits = try await AskSession.candidates(index: index, libraries: [record], terms: terms.isEmpty ? [query] : terms) { self.valid }
        return try await matches(hits, in: id, terms: terms)
    }

    func backlinks(to note: Note) async throws -> [Match] {
        try await checkAccess()
        progress("get_backlinks")
        guard library(DocumentID(libraryID: note.library, relativePath: note.path)) != nil else { throw AgentError.unavailable }
        guard let index = await store?.searchCoordinator.currentIndex() else { throw AgentError.denied }
        return try await matches(index.backlinks(libraryID: note.library, relativePath: note.path, allowedLibraryIDs: [note.library]), in: note.library)
    }

    private func matches(_ hits: [SearchResult], in id: UUID, terms: [String] = []) async throws -> [Match] {
        var results: [Match] = []
        for hit in hits.lazy.filter({ $0.documentID.format == .markdown && $0.libraryID == id }).prefix(12) {
            try await checkAccess()
            guard let record = library(hit.documentID), let state = store?.persistence.fileURL else { continue }
            let snippet = await Task.detached(priority: .userInitiated) { () -> String? in
                guard let read = try? AskExcerpt.read(hit.documentID, library: record, state: state), read.revision == hit.revision else { return nil }
                return AskExcerpt(id: hit.documentID, libraryName: "", read: read, terms: terms, allowFallback: true)?.text
            }.value
            if let snippet { results.append(Match(path: hit.relativePath, snippet: snippet)) }
        }
        return results
    }

    func read(_ note: Note) async throws -> Snapshot {
        try await checkAccess()
        progress("read_document")
        do {
            return try await snapshot(DocumentID(libraryID: note.library, relativePath: note.path))
        } catch {
            try await checkAccess()
            throw AgentError.unavailable
        }
    }

    private func snapshot(_ id: DocumentID) async throws -> Snapshot {
        guard let library = library(id), let state = store?.persistence.fileURL else { throw AgentError.denied }
        return try await Task.detached(priority: .userInitiated) {
            let read = try AskExcerpt.read(id, library: library, state: state)
            guard read.canonicalRelativePath.utf8.elementsEqual(id.relativePath.utf8), read.filesystemIdentity != nil,
                  let markdown = String(data: read.data, encoding: .utf8) else { throw AgentError.denied }
            return Snapshot(revision: read.revision, markdown: markdown)
        }.value
    }
}
