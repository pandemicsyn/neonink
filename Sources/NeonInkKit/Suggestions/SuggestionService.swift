import Foundation
import NeonInkCore
import Observation

public protocol SuggestionKeyStore: Sendable {
    func load() async throws -> String?
    func replace(with key: String?) async throws
}

public enum SuggestionServiceKind: String, Codable, CaseIterable, Sendable {
    case openRouter, claude, codex
}

/// How OpenRouter picks between the companies that run a model.
public enum SuggestionRouting: String, CaseIterable, Sendable {
    case balanced, speed
}

/// Decides whether, where and how to ask for suggestions. Everything is off until someone
/// chooses a service and turns on a library.
@MainActor
@Observable
public final class SuggestionService {
    private struct State: Codable, Equatable {
        // A service from a newer version reads as off instead of losing the other settings.
        var service: String?
        var hasKey = false
        var model: SuggestionModel?
        var routing: String?
        var voiceInstructions: String?
        var voiceEnabled: Bool?
        /// Tied to the folder, so a different folder at the same path has to opt in again.
        var libraries: [UUID: LibraryRootIdentity] = [:]
    }

    private var state = State()
    @ObservationIgnored package var usage: UsageHistory?
    private let file: URL
    private let keys: any SuggestionKeyStore
    private let client: OpenRouterClient
    private let external: [SuggestionServiceKind: any SuggestionProvider]
    private let registeredRoot: (UUID) -> LibraryRootIdentity?
    private let liveRoot: (UUID) -> LibraryRootIdentity?
    private let isWord: (String) -> Bool
    private var generation = 0
    @ObservationIgnored private var active: [UUID: () -> Void] = [:]
    private var resumesAt: ContinuousClock.Instant?

    /// The latest reason suggestions stopped, for Settings.
    public private(set) var problem: SuggestionError?
    public private(set) var changingKey = false
    public private(set) var models: [SuggestionModel] = []
    public private(set) var loadingModels = false

    /// Models that have answered `SuggestionPrompt` well and quickly. The first available one is the default.
    public static let recommendedModels = ["anthropic/claude-haiku-5.5", "openai/gpt-6-luna"]

    public convenience init(
        stateURL: URL, keys: any SuggestionKeyStore, external: [SuggestionServiceKind: any SuggestionProvider] = [:],
        registeredRoot: @escaping (UUID) -> LibraryRootIdentity?, liveRoot: @escaping (UUID) -> LibraryRootIdentity?,
        isWord: @escaping (String) -> Bool
    ) {
        self.init(stateURL: stateURL, keys: keys, external: external, registeredRoot: registeredRoot, liveRoot: liveRoot,
                  isWord: isWord, client: OpenRouterClient())
    }

    init(
        stateURL: URL, keys: any SuggestionKeyStore, external: [SuggestionServiceKind: any SuggestionProvider] = [:],
        registeredRoot: @escaping (UUID) -> LibraryRootIdentity?, liveRoot: @escaping (UUID) -> LibraryRootIdentity?,
        isWord: @escaping (String) -> Bool = { _ in true }, client: OpenRouterClient
    ) {
        file = stateURL.deletingLastPathComponent().appendingPathComponent("suggestions.json")
        self.keys = keys
        self.external = external
        self.registeredRoot = registeredRoot
        self.liveRoot = liveRoot
        self.isWord = isWord
        self.client = client
        // Unreadable settings leave suggestions off. The next change replaces them.
        if let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(State.self, from: data) { state = saved }
    }

    // MARK: - Settings

    public var kind: SuggestionServiceKind? { state.service.flatMap(SuggestionServiceKind.init) }
    public var voiceEnabled: Bool { isReady && state.voiceEnabled == true }

    public func setVoiceEnabled(_ enabled: Bool) throws {
        guard !enabled || isReady else { throw SuggestionError.unavailable }
        try update { $0.voiceEnabled = enabled }
    }

    public var voiceInstructions: String { state.voiceInstructions ?? VoiceEdit.defaultInstructions }

    public func setVoiceInstructions(_ value: String) throws {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try update { $0.voiceInstructions = text.isEmpty || text == VoiceEdit.defaultInstructions ? nil : text }
    }

    public var hasKey: Bool { state.hasKey }
    public var model: SuggestionModel? { state.model }
    public var routing: SuggestionRouting { state.routing.flatMap(SuggestionRouting.init) ?? .speed }

    /// Whether the chosen service has everything it needs.
    public var isReady: Bool {
        switch kind {
        case .openRouter: state.hasKey && state.model != nil && !changingKey
        case .claude, .codex: kind.flatMap { external[$0] } != nil
        case nil: false
        }
    }

    public func isOn(for id: UUID) -> Bool {
        guard let granted = state.libraries[id] else { return false }
        return registeredRoot(id)?.matches(granted) ?? true
    }

    public func isEnabled(for id: UUID) -> Bool { isReady && isOn(for: id) }

    private func update(_ edit: (inout State) -> Void) throws {
        var next = state
        edit(&next)
        // A different recipient needs its own opt-in, even if suggestions were already on.
        if state.service != next.service || (kind == .openRouter && (state.model?.id != next.model?.id || !next.hasKey)) {
            next.voiceEnabled = nil
        }
        guard next != state else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        } catch { throw SuggestionError.storage }
        state = next
        restart()
    }

    /// Drops anything in flight and forgets earlier problems.
    private func restart() {
        generation &+= 1
        active.values.forEach { $0() }
        problem = nil
        resumesAt = nil
    }

    public func setKind(_ kind: SuggestionServiceKind?) async throws {
        let previous = self.kind
        try update { $0.service = kind?.rawValue }
        if let previous, previous != kind { await external[previous]?.stop() }
    }

    public func setModel(_ model: SuggestionModel) throws { try update { $0.model = model } }

    public func setRouting(_ routing: SuggestionRouting) throws { try update { $0.routing = routing.rawValue } }

    public func setOn(_ on: Bool, for id: UUID) throws {
        guard on else { return try update { $0.libraries[id] = nil } }
        guard let root = liveRoot(id) else { throw SuggestionError.folder }
        try update { $0.libraries[id] = root }
    }

    public func revoke(for id: UUID) { try? setOn(false, for: id) }

    public func replaceKey(with value: String?) async throws {
        guard !changingKey else { return }
        let key = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key, !Self.isValid(key) { throw SuggestionError.key }
        changingKey = true
        defer { changingKey = false }
        restart()
        // Settings and Keychain have to agree, even if one of them fails.
        guard let key else {
            try update { $0.hasKey = false }
            do { try await keys.replace(with: nil) } catch {
                try? update { $0.hasKey = true }
                throw SuggestionError.keychain
            }
            return
        }
        do { try await keys.replace(with: key) } catch { throw SuggestionError.keychain }
        do { try update { $0.hasKey = true } } catch {
            try? await keys.replace(with: nil)
            throw error
        }
        restart()
    }

    private static func isValid(_ key: String) -> Bool {
        (1...512).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// Fetches the public model list and picks a default the first time.
    public func loadModels() async throws {
        guard !loadingModels else { return }
        loadingModels = true
        defer { loadingModels = false }
        let latest = try await client.models()
        models = latest
        if let current = state.model {
            // Prices and thinking controls change. Keep a model that left the list, so its error can explain why.
            if let updated = latest.first(where: { $0.id == current.id }), updated != current { try setModel(updated) }
        } else if let first = Self.recommendedModels.lazy.compactMap({ id in latest.first { $0.id == id } }).first {
            try setModel(first)
        }
    }

    // MARK: - Requests

    public func prepare(for id: UUID) {
        guard isEnabled(for: id), !isPaused, let kind, let provider = external[kind] else { return }
        Task {
            // Suggestions may have been turned off before this runs.
            guard isEnabled(for: id), self.kind == kind else { return }
            await provider.prepare()
        }
    }

    private var isPaused: Bool { resumesAt.map { $0 > .now } ?? false }

    private func isAllowed(for id: UUID) -> Bool {
        guard isEnabled(for: id), let granted = state.libraries[id] else { return false }
        return liveRoot(id)?.matches(granted) == true
    }

    /// `noteAllowed` covers what only the app knows, such as whether the note is excluded. It runs again just before sending.
    public func suggest(_ request: SuggestionRequest, for id: UUID, noteAllowed: @escaping @MainActor () -> Bool = { true }) async -> String? {
        guard isAllowed(for: id), noteAllowed(), !isPaused else { return nil }
        let revision = generation
        do {
            let text = try await run(request) { [weak self] in
                guard let self else { return false }
                return revision == generation && isAllowed(for: id) && noteAllowed()
            }
            guard revision == generation, isEnabled(for: id) else { return nil }
            problem = nil
            return text
        } catch {
            guard revision == generation, !(error is CancellationError), !Task.isCancelled else { return nil }
            let reason = error as? SuggestionError ?? .unavailable
            problem = reason
            resumesAt = .now + reason.pause
            return nil
        }
    }

    /// Voice editing has its own opt-in, independent of automatic suggestions.
    public func voiceEdit(_ edit: VoiceEdit, for id: UUID, noteAllowed: @escaping @MainActor () -> Bool) async throws -> String {
        let revision = generation
        guard let root = registeredRoot(id), let kind else { throw SuggestionError.folder }
        let allowed: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && revision == generation && voiceEnabled && noteAllowed() && liveRoot(id)?.matches(root) == true
        }
        guard allowed() else { throw CancellationError() }
        let token = UUID()
        let task = Task { try await requestVoiceEdit(edit, kind: kind, allowed: allowed) }
        active[token] = { task.cancel() }
        defer { active[token] = nil }
        let response = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard allowed() else { throw CancellationError() }
        return response
    }

    private func measured<T>(_ metric: UsageMetric, _ kind: SuggestionServiceKind, _ work: @MainActor () async throws -> T) async rethrows -> T {
        guard let usage else { return try await work() }
        let name = switch kind {
        case .openRouter: "OpenRouter · " + (model?.id ?? "Default")
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
        return try await usage.measure(metric, provider: name, work)
    }

    private func requestVoiceEdit(_ edit: VoiceEdit, kind: SuggestionServiceKind, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard allowed() else { throw CancellationError() }
        let system = VoiceEdit.system(instructions: voiceInstructions)
        let reply: String
        switch kind {
        case .openRouter:
            let key: String?
            do { key = try await keys.load() }
            catch is CancellationError { throw CancellationError() }
            catch { throw SuggestionError.keychain }
            guard allowed(), let model else { throw CancellationError() }
            guard let key, Self.isValid(key) else {
                try? update { $0.hasKey = false }
                throw SuggestionError.key
            }
            reply = try await measured(.voice, kind) { try await client.complete(OpenRouterClient.request(system: system, user: edit.prompt,
                                                                                                          model: model, routing: routing, key: key, tokens: 8192, timeout: 60)) }
        case .codex, .claude:
            guard let provider = external[kind] as? any VoiceEditProvider else { throw SuggestionError.unavailable }
            reply = try await measured(.voice, kind) { try await provider.edit(edit.prompt, system: system, allowed: allowed) }
        }
        guard allowed() else { throw CancellationError() }
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SuggestionError.noAnswer }
        return reply
    }

    /// Sends sample text, never anything from a note.
    public func test() async throws {
        let sample = SuggestionRequest(before: "# Moving day\n\nPack the kitchen first. The boxes are in the", after: "\n")
        let revision = generation
        do {
            guard try await run(sample, allowed: { [weak self] in revision == self?.generation }) != nil else { throw SuggestionError.noAnswer }
            if revision == generation { restart() }
        } catch let error as SuggestionError {
            if revision == generation { problem = error }
            throw error
        }
    }

    /// Keeps hold of the request, so changing a setting stops it instead of only ignoring its answer.
    private func run(_ request: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String? {
        let id = UUID()
        let task = Task { try await ask(request, allowed: allowed) }
        active[id] = { task.cancel() }
        defer { active[id] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Checks `allowed` after every wait that comes before sending.
    private func ask(_ request: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String? {
        switch kind {
        case .openRouter:
            let key: String?
            do { key = try await keys.load() }
            catch is CancellationError { throw CancellationError() }
            catch { throw SuggestionError.keychain }
            try Task.checkCancellation()
            guard allowed(), let model = state.model else { throw CancellationError() }
            guard let key, Self.isValid(key) else {
                // Someone removed it in Keychain Access. Offer to paste it again.
                try? update { $0.hasKey = false }
                throw SuggestionError.key
            }
            let reply = try await measured(.suggestions, .openRouter) { try await client.complete(OpenRouterClient.request(request, model: model, routing: routing, key: key)) }
            return SuggestionText.clean(reply, for: request, isWord: isWord)
        case .claude, .codex:
            guard let kind, let provider = external[kind] else { return nil }
            let reply = try await measured(.suggestions, kind) { try await provider.reply(to: request, allowed: allowed) }
            return SuggestionText.clean(reply, for: request, isWord: isWord)
        case nil: return nil
        }
    }
}
