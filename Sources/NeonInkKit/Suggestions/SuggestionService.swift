import Foundation
import NeonInkCore
import Observation

public protocol SuggestionKeyStore: Sendable {
    func load() async throws -> String?
    func replace(with key: String?) async throws
}

/// Setup may only add a new secret and roll back its own insertion.
package protocol SetupKeyStore: SuggestionKeyStore {
    func insertIfAbsent(_ key: String) async throws -> Bool
    func removeIfMatching(_ key: String) async throws -> Bool
}

public enum SuggestionServiceKind: String, Codable, CaseIterable, Sendable {
    case openRouter, claude, codex
}

/// How OpenRouter picks between the companies that run a model.
public enum SuggestionRouting: String, Codable, CaseIterable, Sendable {
    case balanced, speed
}

/// The account belongs to the provider. Each writing feature selects its own model.
package struct WritingChoice: Codable, Equatable, Sendable {
    package var kind: SuggestionServiceKind
    package var model: SuggestionModel?
    package var routing: SuggestionRouting
    package var tool: String?

    package init(kind: SuggestionServiceKind, model: SuggestionModel? = nil, routing: SuggestionRouting = .speed, tool: String? = nil) {
        self.kind = kind
        self.model = kind == .openRouter ? model : nil
        self.routing = routing
        self.tool = kind == .openRouter ? nil : tool ?? Self.options(kind).first
    }

    package static func options(_ kind: SuggestionServiceKind) -> [String] {
        switch kind {
        case .claude: ["haiku", "sonnet", "opus"]
        case .codex: ["gpt-6-luna", "gpt-6-sol", "gpt-6-astra"]
        case .openRouter: []
        }
    }

    package var name: String {
        if let model { return model.name }
        guard let tool else { return "Choose a model" }
        return tool.replacingOccurrences(of: "gpt-6-", with: "GPT-6 ").capitalized.replacingOccurrences(of: "Gpt", with: "GPT")
    }
}

/// Decides whether, where and how to ask for suggestions. Everything is off until someone
/// chooses a service and turns on a library.
@MainActor
@Observable
public final class SuggestionService {
    private enum UtilityKeyError: Error { case missing }

    private struct UtilitySettings: Codable, Equatable {
        var choice: WritingChoice
        var libraries: [UUID: LibraryRootIdentity]
        var enabled: Bool

        func hasSameAccess(as other: Self?) -> Bool {
            guard let other else { return false }
            return enabled == other.enabled && libraries == other.libraries && choice.kind == other.choice.kind
                && choice.model?.id == other.choice.model?.id && choice.tool == other.choice.tool && choice.routing == other.choice.routing
        }
    }

    private struct State: Codable, Equatable {
        // A service from a newer version reads as off instead of losing the other settings.
        var service: String?
        var hasKey = false
        var rejectedKey: Bool?
        var model: SuggestionModel?
        var routing: String?
        var generalBehavior: String?
        var askBehavior: String?
        var voiceBehavior: String?
        var routerVoiceTools: Bool?
        var voiceUsesTools: Bool?
        var voiceInstructions: String?
        var utility: UtilitySettings?
        var voiceEnabled: Bool?
        var voiceChoice: WritingChoice?
        var tool: String?
        var paused: Bool?
        /// Tied to the folder, so a different folder at the same path has to opt in again.
        var libraries: [UUID: LibraryRootIdentity] = [:]

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            service = try values.decodeIfPresent(String.self, forKey: .service)
            hasKey = try values.decode(Bool.self, forKey: .hasKey)
            rejectedKey = try values.decodeIfPresent(Bool.self, forKey: .rejectedKey)
            model = try values.decodeIfPresent(SuggestionModel.self, forKey: .model)
            routing = try values.decodeIfPresent(String.self, forKey: .routing)
            tool = try values.decodeIfPresent(String.self, forKey: .tool)
            paused = try values.decodeIfPresent(Bool.self, forKey: .paused)
            libraries = try values.decode([UUID: LibraryRootIdentity].self, forKey: .libraries)
            utility = try? values.decode(UtilitySettings.self, forKey: .utility)
            generalBehavior = try values.decodeIfPresent(String.self, forKey: .generalBehavior)
            askBehavior = try values.decodeIfPresent(String.self, forKey: .askBehavior)
            voiceBehavior = try values.decodeIfPresent(String.self, forKey: .voiceBehavior)
            routerVoiceTools = try values.decodeIfPresent(Bool.self, forKey: .routerVoiceTools)
            voiceUsesTools = try values.decodeIfPresent(Bool.self, forKey: .voiceUsesTools)
            voiceInstructions = try values.decodeIfPresent(String.self, forKey: .voiceInstructions)
            voiceEnabled = try values.decodeIfPresent(Bool.self, forKey: .voiceEnabled)
            // Only a missing choice can inherit the legacy shared provider.
            if values.contains(.voiceChoice) {
                voiceChoice = try? values.decode(WritingChoice.self, forKey: .voiceChoice)
                if voiceChoice == nil { voiceEnabled = false }
            }
            if !hasKey || rejectedKey == true, utility?.choice.kind == .openRouter { utility?.enabled = false }
            if service == SuggestionServiceKind.openRouter.rawValue && !hasKey { paused = true }
        }
    }

    private var state = State()
    @ObservationIgnored package var usage: UsageHistory?
    private let file: URL
    private let keys: any SuggestionKeyStore
    private let client: OpenRouterClient
    private let external: [SuggestionServiceKind: any SuggestionProvider]
    @ObservationIgnored package var alternateTools: [String: any SuggestionProvider] = [:]
    private let registeredRoot: (UUID) -> LibraryRootIdentity?
    private let liveRoot: (UUID) -> LibraryRootIdentity?
    private let isWord: (String) -> Bool
    private var utilityRevision = UUID()
    @ObservationIgnored private var currentUtility: (id: UUID, task: Task<String, Error>)?
    private var generation = 0
    private var voiceRevision = UUID()
    @ObservationIgnored private var activeVoice: [UUID: () -> Void] = [:]
    @ObservationIgnored private var active: [UUID: () -> Void] = [:]
    private var resumesAt: ContinuousClock.Instant?

    /// The latest reason suggestions stopped, for Settings.
    public private(set) var problem: SuggestionError?
    package private(set) var keyRevision = UUID()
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
    package var autocomplete: WritingChoice? {
        kind.map { WritingChoice(kind: $0, model: model, routing: routing, tool: state.tool) }
    }

    // Older versions stored a shared provider. Keep its recipient until explicitly changed.
    package var voiceChoice: WritingChoice? { state.voiceChoice ?? (state.voiceEnabled == true ? autocomplete : nil) }
    package var preselectLibraries: Bool { state.service == nil && state.libraries.isEmpty && state.model == nil && state.paused == nil }
    package var autocompletePaused: Bool { state.paused == true }
    public var voiceEnabled: Bool { state.voiceEnabled == true && ready(voiceChoice) }

    private func provider(_ choice: WritingChoice?) -> (any SuggestionProvider)? {
        guard let choice, let tool = choice.tool, WritingChoice.options(choice.kind).contains(tool) else { return nil }
        if tool == WritingChoice.options(choice.kind).first { return external[choice.kind] }
        return alternateTools[tool]
    }

    private func ready(_ choice: WritingChoice?) -> Bool {
        guard let choice else { return false }
        return choice.kind == .openRouter ? state.hasKey && !keyRejected && choice.model != nil && !changingKey : provider(choice) != nil
    }

    package var voiceUsesTools: Bool {
        voiceChoice?.kind == .openRouter ? state.routerVoiceTools == true && voiceChoice?.model?.supportsTools != false : state.voiceUsesTools == true
    }

    package var routerToolsPreference: Bool { state.routerVoiceTools ?? (voiceChoice?.kind != .openRouter) }

    /// Default new setups to tools without expanding access for legacy voice configurations.
    package var voiceToolsPreference: Bool {
        state.voiceUsesTools ?? (voiceChoice == nil || voiceChoice?.kind == .openRouter)
    }

    package func configureVoice(_ choice: WritingChoice, instructions: String, tools: Bool? = nil) throws {
        guard ready(choice) else { throw SuggestionError.unavailable }
        let text = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        try update {
            if choice.kind == .openRouter { $0.routerVoiceTools = choice.model?.supportsTools != false && (tools ?? routerToolsPreference) }
            else { $0.voiceUsesTools = tools ?? voiceToolsPreference }
            $0.voiceChoice = choice
            $0.voiceEnabled = true
            $0.voiceInstructions = text.isEmpty || text == VoiceEdit.defaultInstructions ? nil : text
        }
    }

    package func pauseAutocomplete() throws { try update { $0.paused = true } }

    package func configureAutocomplete(_ choice: WritingChoice, libraries: Set<UUID>) throws {
        guard ready(choice), !libraries.isEmpty else { throw SuggestionError.unavailable }
        var grants: [UUID: LibraryRootIdentity] = [:]
        for id in libraries {
            if isOn(for: id), let previous = state.libraries[id] { grants[id] = previous }
            else if let root = liveRoot(id) { grants[id] = root }
            else { throw SuggestionError.folder }
        }
        let existingVoice = voiceChoice
        try update {
            $0.voiceChoice = existingVoice
            $0.service = choice.kind.rawValue
            $0.tool = choice.tool
            $0.model = choice.model
            $0.routing = choice.routing.rawValue
            $0.paused = false
            $0.libraries = grants
        }
        // Signing in again can fix a paused service without changing any saved choices.
        if problem != nil { restart() }
    }

    public func setVoiceEnabled(_ enabled: Bool) throws {
        guard !enabled || ready(state.voiceChoice ?? autocomplete) else { throw SuggestionError.unavailable }
        let existing = voiceChoice
        try update { $0.voiceChoice = existing; $0.voiceEnabled = enabled }
    }

    package var writingInstructions: WritingInstructions {
        var result = WritingInstructions()
        if let general = state.generalBehavior { result.general = general }
        if let ask = state.askBehavior { result.ask = ask }
        if let voice = state.voiceBehavior { result.voice = voice }
        return result
    }

    package func saveInstructions(_ value: WritingInstructions) throws {
        guard value.valid else { throw SuggestionError.storage }
        try update {
            $0.generalBehavior = value.general == WritingInstructions.generalDefault ? nil : value.general
            $0.askBehavior = value.ask == WritingInstructions.askDefault ? nil : value.ask
            $0.voiceBehavior = value.voice == WritingInstructions.voiceDefault ? nil : value.voice
        }
    }

    public var voiceInstructions: String { state.voiceInstructions ?? VoiceEdit.defaultInstructions }

    public func setVoiceInstructions(_ value: String) throws {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        try update { $0.voiceInstructions = text.isEmpty || text == VoiceEdit.defaultInstructions ? nil : text }
    }

    package var keyRejected: Bool { state.rejectedKey == true }
    public var hasKey: Bool { state.hasKey }
    public var model: SuggestionModel? { state.model }
    public var routing: SuggestionRouting { state.routing.flatMap(SuggestionRouting.init) ?? .speed }

    /// Whether the chosen service has everything it needs.
    public var isReady: Bool {
        ready(autocomplete)
    }

    public func isOn(for id: UUID) -> Bool {
        guard let granted = state.libraries[id] else { return false }
        return registeredRoot(id)?.matches(granted) ?? true
    }

    public func isEnabled(for id: UUID) -> Bool { !autocompletePaused && isReady && isOn(for: id) }

    private func update(_ edit: (inout State) -> Void) throws {
        var next = state
        edit(&next)
        // A different recipient needs its own opt-in, even if suggestions were already on.
        if next.voiceChoice == nil && (state.service != next.service || (kind == .openRouter && state.model?.id != next.model?.id)) {
            next.voiceEnabled = nil
        }
        // Saving a key during voice setup must not resume automatic requests.
        if state.hasKey && !next.hasKey && kind == .openRouter { next.paused = true }
        if state.hasKey && !next.hasKey && voiceChoice?.kind == .openRouter {
            next.voiceChoice = voiceChoice
            next.voiceEnabled = nil
        }
        if !next.hasKey || next.rejectedKey == true, next.utility?.choice.kind == .openRouter { next.utility?.enabled = false }
        guard next != state else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        } catch {
            // A failed preference write cannot make a known bad key usable again in this session.
            if state.hasKey && !keyRejected && (!next.hasKey || next.rejectedKey == true) && !changingKey {
                state = next
                if utilityChoice?.kind == .openRouter { invalidateUtility() }
                restart()
            }
            throw SuggestionError.storage
        }
        let previousTools = activeTools
        let changedUtility = !(next.utility?.hasSameAccess(as: state.utility) ?? (state.utility == nil))
        var writing = next
        writing.utility = state.utility
        // Existing chats keep their prompt. Only a voice prompt change can invalidate a voice request.
        writing.askBehavior = state.askBehavior
        let changedVoice = state.voiceBehavior != next.voiceBehavior || state.voiceInstructions != next.voiceInstructions ||
            (voiceUsesTools && state.generalBehavior != next.generalBehavior)
        writing.generalBehavior = state.generalBehavior
        writing.voiceBehavior = state.voiceBehavior
        writing.voiceInstructions = state.voiceInstructions
        let changedWriting = writing != state
        state = next
        if changedUtility { invalidateUtility() }
        if changedWriting { restart() } else if changedVoice { invalidateVoice() }
        for (tool, helper) in previousTools where activeTools[tool] == nil {
            Task { [weak self] in
                if self?.activeTools[tool] == nil { await helper.stop() }
            }
        }
    }

    private var activeTools: [String: any SuggestionProvider] {
        var tools: [String: any SuggestionProvider] = [:]
        for choice in [autocompletePaused ? nil : autocomplete, voiceEnabled ? voiceChoice : nil, state.utility?.enabled == true ? utilityChoice : nil] {
            if let tool = choice?.tool, let helper = provider(choice) { tools[tool] = helper }
        }
        return tools
    }

    private func invalidateVoice() {
        voiceRevision = UUID()
        activeVoice.values.forEach { $0() }
    }

    /// Drops anything in flight and forgets earlier problems.
    private func restart() {
        generation &+= 1
        invalidateVoice()
        active.values.forEach { $0() }
        problem = nil
        resumesAt = nil
    }

    public func setKind(_ kind: SuggestionServiceKind?) async throws {
        guard kind != self.kind else { return }
        try update { $0.service = kind?.rawValue; $0.tool = nil }
    }

    public func setModel(_ model: SuggestionModel) throws { try update { $0.model = model } }

    public func setRouting(_ routing: SuggestionRouting) throws { try update { $0.routing = routing.rawValue } }

    public func setOn(_ on: Bool, for id: UUID) throws {
        guard on else { return try update { $0.libraries[id] = nil } }
        guard let root = liveRoot(id) else { throw SuggestionError.folder }
        try update { $0.libraries[id] = root }
    }

    public func revoke(for id: UUID) {
        try? update {
            $0.libraries[id] = nil
            $0.utility?.libraries[id] = nil
        }
    }

    public func replaceKey(with value: String?) async throws {
        guard !changingKey else { throw SuggestionError.busy }
        let key = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key, !Self.isValid(key) { throw SuggestionError.key }
        keyRevision = UUID()
        if utilityChoice?.kind == .openRouter { invalidateUtility() }
        changingKey = true
        defer { changingKey = false }
        restart()
        // Settings and Keychain have to agree, even if one of them fails.
        guard let key else {
            let previous = state
            try update { $0.hasKey = false; $0.rejectedKey = nil }
            let removed = state
            do { try await keys.replace(with: nil) } catch {
                try? update {
                    // Never roll back a concurrent preference change or library revocation.
                    if $0 == removed { $0 = previous }
                    else { $0.hasKey = previous.hasKey; $0.rejectedKey = previous.rejectedKey }
                }
                throw SuggestionError.keychain
            }
            return
        }
        do { try await keys.replace(with: key) } catch { throw SuggestionError.keychain }
        do { try update { $0.hasKey = true; $0.rejectedKey = nil } } catch {
            try? await keys.replace(with: nil)
            throw error
        }
        restart()
    }

    package static func isValid(_ key: String) -> Bool {
        (1...512).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// Fetches the public model list and picks a default the first time.
    public func loadModels(selectDefault: Bool = true) async throws {
        guard !loadingModels else { return }
        loadingModels = true
        defer { loadingModels = false }
        let latest = try await client.models()
        models = latest
        // Refresh metadata without changing either recipient, even during voice-only setup.
        try update { settings in
            if let id = settings.model?.id {
                if let updated = latest.first(where: { $0.id == id }) { settings.model = updated }
            } else if selectDefault {
                settings.model = Self.recommendedModels.lazy.compactMap { id in latest.first { $0.id == id } }.first
            }
            if let id = settings.utility?.choice.model?.id {
                if let updated = latest.first(where: { $0.id == id }) { settings.utility?.choice.model = updated }
                else if !latest.isEmpty { settings.utility?.enabled = false }
            }
            if let id = settings.voiceChoice?.model?.id, let updated = latest.first(where: { $0.id == id }) {
                settings.voiceChoice?.model = updated
            }
        }
    }

    // MARK: - Requests

    public func prepare(for id: UUID) {
        guard isEnabled(for: id), !isPaused, let choice = autocomplete, let provider = provider(choice) else { return }
        Task {
            // Suggestions may have been turned off before this runs.
            guard isEnabled(for: id), self.autocomplete == choice else { return }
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
            if reason == .key { try? update { $0.rejectedKey = true } }
            problem = reason
            resumesAt = .now + reason.pause
            return nil
        }
    }

    /// Voice editing has its own opt-in, independent of automatic suggestions.
    public func voiceEdit(_ edit: VoiceEdit, for id: UUID, agent: (any VoiceEditProvider)? = nil, noteAllowed: @escaping @MainActor () -> Bool) async throws -> String {
        let revision = voiceRevision
        guard let root = registeredRoot(id) else { throw SuggestionError.folder }
        let allowed: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && revision == voiceRevision && voiceEnabled && noteAllowed() && liveRoot(id)?.matches(root) == true
        }
        guard allowed() else { throw CancellationError() }
        let token = UUID()
        let task = Task { try await requestVoiceEdit(edit, agent: agent, allowed: allowed) }
        activeVoice[token] = { task.cancel() }
        defer { activeVoice[token] = nil }
        do {
            let response = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard allowed() else { throw CancellationError() }
            return response
        } catch SuggestionError.key {
            if allowed() { try? update { $0.rejectedKey = true } }
            throw SuggestionError.key
        }
    }

    package func measured<T>(_ metric: UsageMetric, _ choice: WritingChoice, _ work: @MainActor () async throws -> T) async rethrows -> T {
        guard let usage else { return try await work() }
        let name = switch choice.kind {
        case .openRouter: "OpenRouter · " + (choice.model?.id ?? "Default")
        case .claude: "Claude Code"
        case .codex: "Codex"
        }
        return try await usage.measure(metric, provider: name, work)
    }

    package func agentExchange(_ body: Data, choice: WritingChoice, revision: UUID, voice: Bool,
                               allowed: @escaping @MainActor () -> Bool) async throws -> Data {
        func check() throws {
            try Task.checkCancellation()
            guard allowed(), choice.kind == .openRouter, ready(choice), keyRevision == revision else { throw CancellationError() }
        }
        try check()
        let key: String?
        do { key = try await keys.load() }
        catch is CancellationError { throw CancellationError() }
        catch { throw SuggestionError.keychain }
        try check()
        guard let key, Self.isValid(key) else {
            try? update { $0.hasKey = false }
            throw SuggestionError.key
        }
        guard let model = choice.model, var input = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              input["model"] as? String == model.id else { throw SuggestionError.model }
        if voice { input["max_tokens"] = 8192 }
        let request = try OpenRouterClient.request(body: input, model: model, key: key, timeout: 60)
        do {
            let data = try await client.checkedResponse(request)
            try check()
            guard !data.isEmpty else { throw SuggestionError.noAnswer }
            return data
        } catch SuggestionError.key {
            try check()
            try? update { $0.rejectedKey = true }
            throw SuggestionError.key
        }
    }

    private func requestVoiceEdit(_ edit: VoiceEdit, agent: (any VoiceEditProvider)?, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard allowed(), let choice = voiceChoice else { throw CancellationError() }
        let tools = voiceUsesTools && (choice.kind != .openRouter || agent != nil)
        guard tools == (agent != nil) else { throw SuggestionError.unavailable }
        let system = writingInstructions.voicePrompt(style: voiceInstructions, tools: tools, localTools: choice.kind == .openRouter && tools)
        let reply: String
        switch choice.kind {
        case .openRouter where agent == nil:
            let key: String?
            do { key = try await keys.load() }
            catch is CancellationError { throw CancellationError() }
            catch { throw SuggestionError.keychain }
            guard allowed(), let model = choice.model else { throw CancellationError() }
            guard let key, Self.isValid(key) else {
                try? update { $0.hasKey = false }
                throw SuggestionError.key
            }
            reply = try await measured(.voice, choice) { try await client.complete(OpenRouterClient.request(system: system, user: edit.prompt,
                                                                                                            model: model, routing: choice.routing, key: key, tokens: 8192, timeout: 60)) }
        case .codex, .claude, .openRouter:
            guard let provider = agent ?? (provider(choice) as? any VoiceEditProvider) else { throw SuggestionError.unavailable }
            reply = try await measured(.voice, choice) { try await provider.edit(edit.prompt, system: system, allowed: allowed) }
        }
        guard allowed() else { throw CancellationError() }
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SuggestionError.noAnswer }
        return reply
    }

    /// Sends sample text, never anything from a note.
    public func test() async throws {
        guard let autocomplete else { throw SuggestionError.unavailable }
        try await testAutocomplete(autocomplete)
    }

    package func testAutocomplete(_ choice: WritingChoice) async throws {
        let sample = SuggestionRequest(before: "# Moving day\n\nPack the kitchen first. The boxes are in the", after: "\n")
        let revision = generation
        do {
            guard try await run(sample, choice: choice, allowed: { [weak self] in revision == self?.generation }) != nil else { throw SuggestionError.noAnswer }
            if revision == generation, choice == autocomplete { restart() }
        } catch let error as SuggestionError {
            if revision == generation, choice == autocomplete { problem = error }
            throw error
        }
    }

    /// Keeps hold of the request, so changing a setting stops it instead of only ignoring its answer.
    private func run(_ request: SuggestionRequest, choice: WritingChoice? = nil, allowed: @escaping @MainActor () -> Bool) async throws -> String? {
        let id = UUID()
        guard let target = choice ?? autocomplete else { return nil }
        let task = Task { try await ask(request, choice: target, allowed: allowed) }
        active[id] = { task.cancel() }
        defer { active[id] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Checks `allowed` after every wait that comes before sending.
    private func ask(_ request: SuggestionRequest, choice: WritingChoice, allowed: @escaping @MainActor () -> Bool) async throws -> String? {
        switch choice.kind {
        case .openRouter:
            let key: String?
            do { key = try await keys.load() }
            catch is CancellationError { throw CancellationError() }
            catch { throw SuggestionError.keychain }
            try Task.checkCancellation()
            guard allowed(), let model = choice.model else { throw CancellationError() }
            guard let key, Self.isValid(key) else {
                // Someone removed it in Keychain Access. Offer to paste it again.
                try? update { $0.hasKey = false }
                throw SuggestionError.key
            }
            let reply = try await measured(.suggestions, choice) { try await client.complete(OpenRouterClient.request(request, model: model, routing: choice.routing, key: key)) }
            return SuggestionText.clean(reply, for: request, isWord: isWord)
        case .claude, .codex:
            guard let provider = provider(choice) else { return nil }
            let reply = try await measured(.suggestions, choice) { try await provider.reply(to: request, allowed: allowed) }
            return SuggestionText.clean(reply, for: request, isWord: isWord)
        }
    }
}

package extension SuggestionService {
    var utilityChoice: WritingChoice? { state.utility?.choice }

    var utilityLibraries: Set<UUID> {
        guard let settings = state.utility else { return [] }
        return Set(settings.libraries.compactMap { id, root in registeredRoot(id)?.matches(root) == true ? id : nil })
    }

    private func utilityReady(_ choice: WritingChoice) -> Bool {
        guard ready(choice) else { return false }
        if choice.kind == .openRouter {
            guard let model = choice.model, !model.id.isEmpty else { return false }
            return models.isEmpty || models.contains { $0.id == model.id }
        }
        return provider(choice) is any UtilityProvider
    }

    var utilityConfiguration: UtilityConfiguration? {
        guard let settings = state.utility, settings.enabled, utilityReady(settings.choice) else { return nil }
        let ids = utilityLibraries
        guard !ids.isEmpty else { return nil }
        return UtilityConfiguration(revision: utilityRevision, choice: settings.choice, libraryIDs: ids)
    }

    func configureUtility(_ choice: WritingChoice, libraries: Set<UUID>) throws {
        guard utilityReady(choice), !libraries.isEmpty else { throw UtilityRequest.Failure.access }
        var grants: [UUID: LibraryRootIdentity] = [:]
        for id in libraries {
            guard let root = registeredRoot(id), liveRoot(id)?.matches(root) == true else { throw SuggestionError.folder }
            grants[id] = root
        }
        try update { $0.utility = UtilitySettings(choice: choice, libraries: grants, enabled: true) }
    }

    func pauseUtility() throws { try update { $0.utility?.enabled = false } }

    private func invalidateUtility() {
        utilityRevision = UUID()
        currentUtility?.task.cancel()
        currentUtility = nil
    }

    func allowsUtility(in id: UUID) -> Bool {
        guard let settings = state.utility, settings.enabled, utilityReady(settings.choice),
              let grant = settings.libraries[id], registeredRoot(id)?.matches(grant) == true else { return false }
        return liveRoot(id)?.matches(grant) == true
    }

    func runUtility(_ request: UtilityRequest, configuration: UtilityConfiguration, libraries: Set<UUID>,
                    stillCurrent: @escaping @MainActor () -> Bool) async throws -> String {
        try Task.checkCancellation()
        guard !libraries.isEmpty, configuration == utilityConfiguration, libraries.allSatisfy(allowsUtility) else {
            throw UtilityRequest.Failure.access
        }
        guard stillCurrent() else { throw CancellationError() }
        let prompt = try request.prompt()
        currentUtility?.task.cancel()
        let id = UUID()
        let allowed: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !Task.isCancelled && currentUtility?.id == id && configuration == utilityConfiguration
                && libraries.allSatisfy(allowsUtility) && stillCurrent()
        }
        let task = Task {
            guard allowed() else { throw CancellationError() }
            guard let choice = utilityChoice else { throw CancellationError() }
            let reply: String
            switch choice.kind {
            case .openRouter:
                let key: String?
                do { key = try await keys.load() }
                catch is CancellationError { throw CancellationError() }
                catch { throw SuggestionError.keychain }
                guard allowed(), let model = choice.model else { throw CancellationError() }
                guard let key, Self.isValid(key) else { throw UtilityKeyError.missing }
                let body = try OpenRouterClient.request(system: request.system, user: prompt, model: model, routing: choice.routing,
                                                        key: key, tokens: request.tokens + (model.alwaysThinks ? 2048 : 0), timeout: TimeInterval(request.timeoutSeconds))
                reply = try await measured(.utility, choice) { try await client.complete(body, requireComplete: true) }
            case .claude, .codex:
                guard let helper = provider(choice) as? any UtilityProvider else { throw UtilityRequest.Failure.unavailable }
                // Like a voice request, each call gets fresh instructions and an isolated conversation.
                reply = try await measured(.utility, choice) { try await helper.complete(prompt, system: request.system, within: .seconds(request.timeoutSeconds), allowed: allowed) }
            }
            return try request.response(reply)
        }
        currentUtility = (id, task)
        defer { if currentUtility?.id == id { currentUtility = nil } }
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        guard allowed() else { throw CancellationError() }
        do { return try result.get() }
        catch UtilityKeyError.missing {
            try? update { $0.hasKey = false }
            throw SuggestionError.key
        } catch SuggestionError.key {
            try? update { $0.rejectedKey = true }
            throw SuggestionError.key
        } catch SuggestionError.usageLimit(let name) { throw UtilityRequest.Failure.planLimit(name) }
        catch SuggestionError.busy { throw UtilityRequest.Failure.busy }
        catch SuggestionError.unavailable { throw UtilityRequest.Failure.unavailable }
    }
}

package extension SuggestionService {
    /// Browsing during setup must not select a model or update existing grants.
    func setupModels() async throws -> [SuggestionModel] {
        if !models.isEmpty { return models }
        return try await client.models()
    }

    enum SetupError: LocalizedError {
        case sharedSettings, keyChanged, existingKey, rollback, missingKey
        package var errorDescription: String? {
            switch self {
            case .sharedSettings: "This would change existing writing settings. Clear the conflicting choice or review it in Settings → Writing."
            case .missingKey: "We couldn’t find a usable OpenRouter key. Replace the key in Settings → Writing or clear the OpenRouter choices."
            case .keyChanged: "The OpenRouter key changed. Clear the OpenRouter choices and choose those models again."
            case .existingKey: "Keychain already has an OpenRouter key. Enter that same key to use it, or clear the OpenRouter choices and review the key in Settings → Writing."
            case .rollback: "The choices weren’t saved. We couldn’t remove the new OpenRouter key. Check Keychain before trying again."
            }
        }
    }

    /// Add only the requested grants. All choices share one atomic preferences write.
    func saveSetup(for library: LibraryRecord, utility: WritingChoice?, completion: WritingChoice?,
                   voice: WritingChoice?, newKey: String?, voiceTools: Bool? = nil, expectedKeyRevision: UUID? = nil) async throws {
        let choices = [utility, completion, voice].compactMap { $0 }
        guard !choices.isEmpty else { return }
        let router = choices.contains { $0.kind == .openRouter }
        guard !changingKey else { throw SuggestionError.busy }
        guard !router || expectedKeyRevision == nil || expectedKeyRevision == keyRevision else { throw SetupError.keyChanged }
        guard let root = library.rootIdentity, registeredRoot(library.id)?.matches(root) == true,
              liveRoot(library.id)?.matches(root) == true else { throw SuggestionError.folder }
        for choice in choices {
            if choice.kind == .openRouter {
                guard let model = choice.model, !model.id.isEmpty,
                      models.isEmpty || models.contains(where: { $0.id == model.id }) else { throw SuggestionError.model }
            } else {
                guard let helper = provider(choice),
                      choice != utility || helper is any UtilityProvider,
                      choice != voice || helper is any VoiceEditProvider else { throw SuggestionError.model }
            }
        }
        let previous = state
        var next = state
        if let utility {
            var grants = state.utility?.libraries ?? [:]
            if grants.keys.contains(where: { $0 != library.id }),
               state.utility?.enabled != true || utilityChoice != utility { throw SetupError.sharedSettings }
            grants[library.id] = root
            next.utility = UtilitySettings(choice: utility, libraries: grants, enabled: true)
        }
        if let completion {
            if state.libraries.keys.contains(where: { $0 != library.id }),
               autocompletePaused || autocomplete != completion { throw SetupError.sharedSettings }
            next.voiceChoice = voiceChoice
            next.service = completion.kind.rawValue
            next.tool = completion.tool
            next.model = completion.model
            next.routing = completion.routing.rawValue
            next.paused = false
            next.libraries[library.id] = root
        }
        if let voice {
            // Keep an active choice even if its key is temporarily unavailable.
            // A model someone turned off is just a remembered preference.
            guard state.voiceEnabled != true || voiceChoice == nil || voiceChoice == voice else { throw SetupError.sharedSettings }
            if voice.kind == .openRouter { next.routerVoiceTools = voice.model?.supportsTools != false && (voiceTools ?? routerToolsPreference) }
            else { next.voiceUsesTools = voiceTools ?? voiceToolsPreference }
            next.voiceChoice = voice
            next.voiceEnabled = true
        }
        guard router else { return try update { $0 = next } }
        guard !keyRejected else { throw SetupError.missingKey }
        guard !hasKey || newKey == nil else { throw SetupError.keyChanged }
        guard let store = keys as? any SetupKeyStore else { throw SuggestionError.keychain }
        let entered = newKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !hasKey {
            guard let entered, Self.isValid(entered) else { throw SuggestionError.key }
            // A recovered key must never reactivate an unrelated tool.
            guard voice != nil || voiceChoice?.kind != .openRouter || state.voiceEnabled != true,
                  completion != nil || kind != .openRouter || autocompletePaused,
                  utility != nil || utilityChoice?.kind != .openRouter || state.utility?.enabled != true else {
                throw SetupError.sharedSettings
            }
        }
        changingKey = true
        defer { changingKey = false }
        var inserted: String?
        do {
            if let entered {
                if try await store.insertIfAbsent(entered) {
                    inserted = entered
                }
                // Only adopt an orphan if the person supplied the very same secret.
                guard try await store.load() == entered else { throw SetupError.existingKey }
            } else {
                guard let saved = try await store.load(), Self.isValid(saved) else { throw SetupError.missingKey }
            }
            try Task.checkCancellation()
            guard state == previous else { throw SetupError.sharedSettings }
            guard registeredRoot(library.id)?.matches(root) == true,
                  liveRoot(library.id)?.matches(root) == true else { throw SuggestionError.folder }
            next.hasKey = true
            next.rejectedKey = nil
            try update { $0 = next }
            if !previous.hasKey { keyRevision = UUID() }
        } catch {
            if let inserted, await (try? store.removeIfMatching(inserted)) != true { throw SetupError.rollback }
            if error is SetupError || error is SuggestionError || error is CancellationError { throw error }
            throw SuggestionError.keychain
        }
    }
}

package extension SuggestionModel {
    func setupPricing(autocomplete: Bool) -> String {
        if autocomplete, let dollarsPerThousand, dollarsPerThousand > 0 {
            return "About \(dollarsPerThousand.formatted(.currency(code: "USD").precision(.fractionLength(2...4)))) for 1,000 suggestions."
        }
        let speed = alwaysThinks ? "This model thinks first and may respond slowly. " : ""
        guard let promptPrice, let completionPrice, promptPrice >= 0, completionPrice >= 0 else {
            return speed + "Price unavailable."
        }
        if promptPrice == 0, completionPrice == 0 { return speed + "Free within OpenRouter’s request limits." }
        func price(_ rate: Double) -> String {
            (rate * 1_000_000).formatted(.currency(code: "USD").precision(.fractionLength(2...4)))
        }
        return speed + "\(price(promptPrice)) input · \(price(completionPrice)) output per million tokens."
    }
}
