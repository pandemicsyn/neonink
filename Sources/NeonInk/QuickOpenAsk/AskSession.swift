import Foundation
import NeonInkCore
import NeonInkKit
import Observation

struct AskSubmission: Equatable {
    let question: String
    let sources: [AskExcerpt]
    let context: String?

    init?(question: String, sources: [AskExcerpt], previous: AskAnswer?, includePrevious: Bool) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4000, !sources.isEmpty else { return nil }
        if includePrevious {
            guard let previous, previous.sources == sources, previous.text.utf8.count <= 12000 else { return nil }
            context = previous.text
        } else {
            context = nil
        }
        self.question = trimmed
        self.sources = sources
    }

    var request: UtilityRequest {
        .ask(question: question, excerpts: sources.map(\.text), followUp: context)
    }
}

struct AskSearchInput: Equatable {
    let question: String
    let keywords: String
    let currentOnly: Bool
    let document: DocumentID?

    func accepts(_ input: Self, reusing: Bool, configurationCurrent: Bool) -> Bool {
        configurationCurrent && (reusing || question == input.question) && keywords == input.keywords &&
            currentOnly == input.currentOnly && document == input.document
    }
}

@MainActor @Observable
final class AskSession {
    unowned let store: AppStore
    struct Turn: Identifiable {
        let id = UUID()
        let question: String
        let answer: AskAnswer
    }

    enum Surface { case hidden, sheet, beside, note }
    var surface: Surface = .hidden
    var recipe: SavedCommand?
    private struct Draft {
        let text: String
        let command: SavedCommand?
    }

    private var drafts: [Draft] = []
    var parkedDraft: String? { drafts.last?.text }
    var hasAnswers: Bool { answer != nil || !history.isEmpty }

    private var unfinished: Draft? {
        guard answer == nil, !question.isEmpty else { return nil }
        return Draft(text: question, command: recipe)
    }

    func startSeparate(_ text: String, command: SavedCommand?) {
        if let pendingQuestion { drafts.append(Draft(text: pendingQuestion, command: nil)) }
        if let unfinished { drafts.append(unfinished) }
        hide()
        surface = .sheet
        loadDraft(Draft(text: text, command: command))
    }

    private func loadDraft(_ draft: Draft) {
        resetAccess()
        question = draft.text
        keywords = ""
        currentOnly = false
        pendingQuestion = nil
        recipe = draft.command
        notice = nil
    }

    func closeConversation() {
        guard let draft = drafts.popLast() else { store.endAsk(); return }
        loadDraft(draft)
        hide()
    }

    func restoreDraft() {
        guard !busy, pendingQuestion == nil, let draft = drafts.popLast() else { return }
        if let unfinished { drafts.insert(unfinished, at: 0) }
        loadDraft(draft)
    }

    var requestText: String {
        guard let recipe, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return question }
        return recipe.instructions + "\n\n" + question
    }

    private(set) var origin: NavigationEntry?
    private var checkedOrigin = false
    @ObservationIgnored private var expiry: Task<Void, Never>?
    private(set) var history: [Turn] = []
    private(set) var pendingQuestion: String?
    private(set) var lastInteraction = Date.now

    func touch() {
        lastInteraction = .now
        guard expiry == nil else { return }
        expiry = Task { [weak self, weak store] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, let store, store.askSession === self else { return }
                if expireIfIdle(at: .now) { return }
            }
        }
    }

    @discardableResult func expireIfIdle(at date: Date) -> Bool {
        guard !busy, date.timeIntervalSince(lastInteraction) >= 1800, store.askSession === self else { return false }
        store.endAsk()
        return true
    }

    func end() {
        cancel()
        disconnect()
        expiry?.cancel()
        expiry = nil
        surface = .hidden
    }

    func hide() {
        cancel()
        surface = .hidden
        origin = nil
        checkedOrigin = false
        touch()
    }

    func resume(_ text: String) {
        cancel()
        touch()
        pendingQuestion = nil
        surface = .sheet
        if configuration != store.utilityConfiguration { resetAccess() }
        checkScope()
        guard !text.isEmpty else { return }
        if answer != nil { followUp() }
        if !question.isEmpty && question != text {
            pendingQuestion = text
        } else {
            recipe = nil
            question = text
        }
    }

    func resolveDraft(replace: Bool) {
        if replace, let pendingQuestion { recipe = nil; question = pendingQuestion }
        pendingQuestion = nil
    }

    func dictate(_ text: String) {
        guard !busy, answer == nil else { return }
        if !question.isEmpty, question.last?.isWhitespace == false { question += " " }
        question += text
    }

    func resetAccess() {
        cancel()
        disconnect()
        manual = false
        if answer != nil { question = "" }
        configuration = store.utilityConfiguration
        history = []
        previous = nil
        answer = nil
        searched = nil
        excerpts = []
        includePrevious = false
        reusing = false
        excluded = []
        notice = Self.stale
    }

    func open(_ source: AskExcerpt) {
        guard configurationCurrent, current(source) else {
            notice = "This source changed or is unavailable. Ask again."
            return
        }
        cancel()
        touch()
        notice = nil
        if !checkedOrigin {
            origin = store.currentDocumentID.map(store.navigationEntry)
            checkedOrigin = true
        }
        if store.passageResearch != nil { store.closeResearch(restore: false) }
        surface = store.readerContainerWidth < 760 ? .note : .beside
        store.isQuickOpenPresented = false
        store.startDocumentOpen(DocumentOpenRequest(id: source.id, keepMiddlePane: true, passage: source.passage, askSource: source))
    }

    func returnToReading() {
        guard let origin else { return }
        guard store.library(for: origin.documentID.libraryID) != nil else {
            if surface == .note { surface = .beside }
            notice = "The original note is no longer available."
            return
        }
        self.origin = nil
        hide()
        store.isQuickOpenPresented = false
        store.restoreNavigation(origin)
    }

    var question: String { didSet { touch() } }
    var keywords = "" { didSet { if keywords != oldValue { touch(); reuseSources = false } } }
    var currentOnly = false { didSet { if currentOnly != oldValue { reuseSources = false } } }
    var includePrevious = false
    var excluded = Set<DocumentID>()
    private(set) var excerpts: [AskExcerpt] = []
    private(set) var configuration: UtilityConfiguration?
    private(set) var answer: AskAnswer?
    private(set) var previous: AskAnswer?
    var notice: String?

    enum Activity {
        case searching
        case asking(usageNotice: String)
    }

    private(set) var activity: Activity?
    var busy: Bool { activity != nil }
    var sending: Bool {
        if case .asking = activity { return true }
        return false
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    init(store: AppStore, question: String) {
        self.store = store
        self.question = question
        configuration = store.utilityConfiguration
    }

    var selected: [AskExcerpt] { excerpts.filter { !excluded.contains($0.id) } }

    private var searched: AskSearchInput?
    private var input: AskSearchInput {
        .init(question: question, keywords: keywords, currentOnly: currentOnly, document: currentOnly ? store.currentDocumentID : nil)
    }

    private var configurationCurrent: Bool {
        configuration != nil && configuration == store.utilityConfiguration
    }

    var needsRefresh: Bool {
        searched?.accepts(input, reusing: reuseSources, configurationCurrent: configurationCurrent) != true
    }

    var canReuseSources: Bool {
        guard let previous, configurationCurrent else { return false }
        return previous.sources.allSatisfy { available($0.id) && (!currentOnly || $0.id == store.currentDocumentID) }
    }

    private var reusing = false
    var reuseSources: Bool {
        get { reusing }
        set {
            guard newValue != reusing else { return }
            if newValue {
                guard !busy, canReuseSources, let previous else { return }
                excerpts = previous.sources
                excluded.subtract(previous.sources.map(\.id))
                searched = input
            } else {
                excerpts = []
                searched = nil
            }
            includePrevious = false
            reusing = newValue
        }
    }

    var submission: AskSubmission? {
        guard !needsRefresh else { return nil }
        return AskSubmission(question: requestText, sources: selected, previous: previous, includePrevious: includePrevious)
    }

    var manual = false
    private var router: RouterNoteAgent?
    private var agent: AgentConnection?
    private var connectedScope: AskAgentScope?
    private(set) var progress = ""

    private func disconnect() {
        agent?.stop()
        router = nil
        agent = nil
        connectedScope = nil
    }

    func checkScope() {
        if let connectedScope, connectedScope != AskAgentScope(store) {
            resetAccess()
            notice = "Library access changed. Start a new conversation."
        }
    }

    func askAgent() {
        checkScope()
        guard !manual, !busy, answer == nil, let configuration, configurationCurrent,
              let scope = AskAgentScope(store), !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              requestText.utf8.count <= 12000 else { return }
        touch()
        cancel()
        let run = generation
        let request = requestText
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return generation == run && configurationCurrent && scope == AskAgentScope(store) && request == requestText
        }
        notice = nil
        activity = .asking(usageNotice: configuration.usageNotice)
        progress = "Connecting…"
        task = Task { [self, store] in
            defer { if generation == run { activity = nil; touch() } }
            do {
                guard valid() else { throw CancellationError() }
                connectedScope = scope
                let report: @MainActor (String) -> Void = { [weak self] name in
                    guard let self, generation == run else { return }
                    switch name.replacingOccurrences(of: "mcp__neonink_mac__", with: "") {
                    case "search", "list_documents", "list_tags": progress = "Searching notes…"
                    case "get_outline", "read_document", "read_section", "get_metadata": progress = "Reading notes…"
                    case "get_backlinks": progress = "Checking links…"
                    default: progress = "Working…"
                    }
                }
                let input = try scope.input(request, store: store)
                let text: String
                if let server = scope.server {
                    let connection = try agent ?? AgentConnection(choice: configuration.choice, port: server.port,
                                                                  instructions: store.suggestionService.writingInstructions, askLibraries: scope.ids)
                    agent = connection
                    connection.progress = report
                    text = try await store.usage.measure(.utility, provider: configuration.serviceName) {
                        try await connection.turn(input, allowed: valid)
                    }
                } else {
                    let connection = try router ?? RouterNoteAgent(store: store, choice: configuration.choice, libraries: scope.ids)
                    router = connection
                    text = try await store.suggestionService.measured(.utility, configuration.choice) {
                        try await connection.turn(input, system: store.suggestionService.writingInstructions.readOnlyPrompt,
                                                  allowed: valid, progress: report)
                    }
                }
                guard valid() else { throw CancellationError() }
                let reply = try AskAgentReply.parse(text)
                var sources = [AskExcerpt]()
                for source in reply.sources {
                    let id = DocumentID(libraryID: source.library_id, relativePath: source.path)
                    guard scope.ids.contains(id.libraryID), id.format == .markdown, available(id),
                          let library = store.library(for: id.libraryID) else { break }
                    let label = store.libraryLabel(for: id.libraryID)
                    let state = store.persistence.fileURL
                    let excerpt = await Task.detached(priority: .userInitiated) {
                        let read = try AskExcerpt.read(id, library: library, state: state)
                        return AskExcerpt(id: id, libraryName: label, read: read, quote: source.quote)
                    }.result
                    guard valid() else { throw CancellationError() }
                    guard let value = try? excerpt.get() else { break }
                    sources.append(value)
                }
                // Never renumber citations or point a label at a different document.
                if sources.count != reply.sources.count {
                    notice = "Some quotes couldn’t be verified. Ask again for exact passages."
                    sources = []
                }
                answer = AskAnswer(text: reply.answer, sources: sources)
            } catch {
                guard generation == run else { return }
                disconnect()
                let message = (error as? SuggestionError)?.voiceMessage ?? (error as? LocalizedError)?.errorDescription
                notice = valid() || (error as? SuggestionError) == .key ? (message ?? "The agent stopped. Try again.") : "Access changed. Check your settings and try again."
                if !history.isEmpty { notice = (notice ?? "") + " Your next question starts a new conversation." }
            }
        }
    }

    func cancel() {
        if busy, agent != nil || router != nil {
            disconnect()
            if !history.isEmpty { notice = "Your next question starts a new conversation." }
        }
        generation = UUID()
        task?.cancel()
        task = nil
        activity = nil
    }

    static func candidates(index: SearchIndex, libraries: [LibraryRecord], terms: [String],
                           authorized: () -> Bool) async throws -> [SearchResult] {
        var scores: [DocumentID: (hit: SearchResult, count: Int, rank: Int)] = [:]
        for term in terms {
            try Task.checkCancellation()
            guard authorized() else { throw CancellationError() }
            let hits = try await index.search(term, in: libraries, limit: 20)
            for (rank, hit) in hits.enumerated() where hit.documentID.format == .markdown {
                let previous = scores[hit.documentID]
                scores[hit.documentID] = (hit, (previous?.count ?? 0) + 1, (previous?.rank ?? 0) + rank)
            }
        }
        guard authorized() else { throw CancellationError() }
        return scores.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            if lhs.hit.relativePath != rhs.hit.relativePath { return lhs.hit.relativePath < rhs.hit.relativePath }
            return lhs.hit.libraryID.uuidString < rhs.hit.libraryID.uuidString
        }.map(\.hit)
    }

    func refresh() {
        touch()
        cancel()
        notice = nil
        includePrevious = false
        excerpts = []
        searched = nil
        reusing = false
        let query = input
        let latest = store.utilityConfiguration
        if configuration != latest { resetAccess() }
        configuration = latest
        guard let configuration else { return }
        let run = generation
        let terms = AskExcerpt.terms(keywords.isEmpty ? question : keywords)
        let current = store.currentDocumentID
        let only = currentOnly
        let useCurrentFallback = terms.isEmpty || only
        let libraries = store.libraries.filter {
            configuration.libraryIDs.contains($0.id) && !store.offlineLibraryIDs.contains($0.id) &&
                $0.pendingReviewReset == nil && $0.pendingCollectionIndex == nil
        }
        activity = .searching
        task = Task { [store] in
            defer { if generation == run { activity = nil; touch() } }
            var candidates: [DocumentID] = []
            var indexedRevisions: [DocumentID: String] = [:]
            if let current, configuration.libraryIDs.contains(current.libraryID) { candidates.append(current) }
            if !only {
                do {
                    guard let index = await store.searchCoordinator.currentIndex() else { throw CommandDestination.Failure.unavailable }
                    let matches = try await Self.candidates(index: index, libraries: libraries, terms: terms) {
                        generation == run && store.utilityConfiguration == configuration &&
                            libraries.allSatisfy { !store.offlineLibraryIDs.contains($0.id) && store.library(for: $0.id) == $0 }
                    }
                    for match in matches {
                        indexedRevisions[match.documentID] = match.revision
                        if match.documentID != current { candidates.append(match.documentID) }
                    }
                } catch {
                    guard generation == run else { return }
                    notice = "Search couldn’t check all your notes. Try finding the passages again."
                }
            }
            var found: [AskExcerpt] = []
            for id in candidates.prefix(18) {
                guard generation == run, configuration == store.utilityConfiguration else { return }
                guard id.format == .markdown, let library = libraries.first(where: { $0.id == id.libraryID }),
                      available(id) else { continue }
                let label = store.libraryLabel(for: id.libraryID)
                let state = store.persistence.fileURL
                let indexedRevision = indexedRevisions[id]
                let excerpt = await Task.detached(priority: .userInitiated) {
                    let read = try AskExcerpt.read(id, library: library, state: state)
                    // A title-only hit can use the opening lines, but a stale hit
                    // must never offer unrelated text from a replacement note.
                    let fallback = indexedRevision == read.revision || (current == id && useCurrentFallback)
                    return AskExcerpt(id: id, libraryName: label, read: read, terms: terms, allowFallback: fallback)
                }.result
                guard generation == run else { return }
                if let value = try? excerpt.get(), available(id) { found.append(value) }
                if found.count == 6 { break }
            }
            guard generation == run, configuration == store.utilityConfiguration, !only || store.currentDocumentID == current else { return }
            guard input == query else { return }
            searched = query
            excerpts = found.filter { available($0.id) }
        }
    }

    private func available(_ id: DocumentID) -> Bool {
        guard !store.offlineLibraryIDs.contains(id.libraryID), store.library(for: id.libraryID)?.pendingCollectionIndex == nil,
              let snapshot = store.latestSnapshotsByLibrary[id.libraryID]?.documents[id],
              !snapshot.item.isCloudOnly else { return false }
        return store.allowsUtility(for: id)
    }

    func current(_ source: AskExcerpt) -> Bool {
        guard available(source.id), let library = store.library(for: source.id.libraryID),
              let read = try? AskExcerpt.read(source.id, library: library, state: store.persistence.fileURL) else { return false }
        return source.matches(read)
    }

    func send() {
        guard !busy, answer == nil, let submission, let configuration else { return }
        touch()
        cancel()
        let run = generation
        let valid: @MainActor () -> Bool = { [weak self] in
            guard let self, generation == run, self.configuration == configuration, store.utilityConfiguration == configuration,
                  AskSubmission(question: requestText, sources: selected, previous: previous, includePrevious: includePrevious) == submission else { return false }
            // The utility callback runs synchronously after service setup. Reopen the bounded
            // files here too, since filesystem notifications can lag behind an external save.
            return submission.sources.allSatisfy { self.current($0) }
        }
        activity = .asking(usageNotice: configuration.usageNotice)
        notice = nil
        task = Task { [store] in
            defer { if generation == run { activity = nil; touch() } }
            do {
                guard generation == run else { return }
                guard valid() else { notice = Self.stale; return }
                let result = try await store.runUtility(submission.request, configuration: configuration,
                                                        documents: Set(submission.sources.map(\.id)), stillCurrent: valid)
                guard generation == run else { return }
                guard valid() else { notice = Self.stale; return }
                answer = AskAnswer(text: result, sources: submission.sources)
            } catch {
                guard generation == run else { return }
                notice = Self.failure(error, valid: valid)
            }
        }
    }

    static func failure(_ error: Error, valid: () -> Bool) -> String? {
        if error as? SuggestionError == .key { return error.localizedDescription }
        guard valid() else { return stale }
        return error is CancellationError ? nil : error.localizedDescription
    }

    static let stale = "A note or your Writing settings changed. Check your sources and ask again."

    func followUp() {
        guard let answer, !busy else { return }
        recipe = nil
        history.append(Turn(question: question, answer: answer))
        if history.count > 12 { history.removeFirst() }
        previous = answer
        searched = nil
        excerpts = []
        reusing = false
        keywords = ""
        self.answer = nil
        question = ""
        includePrevious = false
        notice = nil
    }
}

extension AppStore {
    func beginAsk(_ question: String) {
        askSession?.expireIfIdle(at: .now)
        let session = askSession ?? AskSession(store: self, question: "")
        askSession = session
        session.resume(question)
    }

    func endAsk() {
        askSession?.end()
        askSession = nil
    }
}
