import Darwin
import Foundation
import NeonInkCore
import Observation

private extension ResearchRequester {
    var isReader: Bool {
        if case .reader = self { return true }
        return false
    }
}

public protocol ExaKeyStore: Sendable {
    func load() async throws -> String?
    func replace(with key: String?) async throws
}

/// One service per workspace. All callers share the same durable monthly estimate.
/// Reserve before dispatch and retain the estimate on ambiguous transport failures.
@MainActor
@Observable
public final class ExaResearchService: WorkspaceResearch {
    private struct Grant: Codable {
        let root: LibraryRootIdentity
        var agents = false
    }

    private struct State: Codable {
        var hasKey = false
        var grants: [UUID: Grant] = [:]
        var limitCents = 500
        var month = 0
        var mills = 0
    }

    private var state = State()
    private let file: URL
    private var lastSaved: Data?
    private let keys: any ExaKeyStore
    private let client: ExaClient
    private let now: () -> Date
    private let root: (UUID, ResearchRequester) -> LibraryRootIdentity?
    private var generation = 0
    private var agentGeneration = 0

    public func invalidateAgentRequests() { agentGeneration += 1 }
    public private(set) var storageFailed = false
    public private(set) var changingKey = false

    public convenience init(
        stateURL: URL, keys: any ExaKeyStore,
        root: @escaping (UUID, ResearchRequester) -> LibraryRootIdentity?
    ) {
        self.init(stateURL: stateURL, keys: keys, root: root, client: ExaClient(), now: Date.init)
    }

    init(
        stateURL: URL, keys: any ExaKeyStore,
        root: @escaping (UUID, ResearchRequester) -> LibraryRootIdentity?,
        client: ExaClient, now: @escaping () -> Date
    ) {
        file = stateURL.deletingLastPathComponent().appendingPathComponent("research.json")
        self.keys = keys
        self.root = root
        self.client = client
        self.now = now
        do {
            let data = try Data(contentsOf: file)
            state = try JSONDecoder().decode(State.self, from: data)
            lastSaved = data
            guard (0...1_000_000).contains(state.limitCents), (0...10_000_000).contains(state.mills) else {
                throw ExaError.storage
            }
        } catch CocoaError.fileReadNoSuchFile {
            // New workspace. Do not access Keychain until the reader opts in.
        } catch {
            storageFailed = true
        }
    }

    private var month: Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let date = now()
        return calendar.component(.year, from: date) * 100 + calendar.component(.month, from: date)
    }

    public var limitCents: Int { state.limitCents }
    public var estimatedMills: Int { state.month == month ? state.mills : 0 }
    public var hasKey: Bool { state.hasKey }
    public func enabled(for id: UUID) -> Bool { state.grants[id] != nil }
    public func agentsEnabled(for id: UUID) -> Bool { state.grants[id]?.agents == true }

    private func update(_ edit: (inout State) -> Void) throws {
        guard !storageFailed else { throw ExaError.storage }
        var next = state
        edit(&next)
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            // A second process or a damaged ledger must never overwrite a newer
            // reservation or restore revoked grants from a stale in-memory copy.
            let lock = open(file.path + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
            guard lock >= 0 else { throw ExaError.storage }
            defer { close(lock) }
            do {
                guard try Data(contentsOf: file) == lastSaved else { throw ExaError.storage }
            } catch CocoaError.fileReadNoSuchFile where lastSaved == nil {}
            let data = try JSONEncoder().encode(next)
            try data.write(to: file, options: .atomic)
            lastSaved = data
            state = next
        } catch {
            storageFailed = true
            throw ExaError.storage
        }
    }

    public func setLimit(cents: Int) throws {
        guard (0...1_000_000).contains(cents) else { throw ExaError.invalidRequest }
        try update { $0.limitCents = cents }
    }

    public func setEnabled(_ enabled: Bool, for id: UUID) throws {
        guard enabled || self.enabled(for: id) else { return }
        generation += 1
        if enabled {
            guard hasKey, !changingKey, let identity = root(id, .reader) else { throw ExaError.disabled }
            try update { $0.grants[id] = Grant(root: identity) }
        } else {
            try update { $0.grants[id] = nil }
        }
    }

    public func setAgents(_ enabled: Bool, for id: UUID) throws {
        guard let grant = state.grants[id], grant.agents != enabled else { return }
        if enabled {
            guard hasKey, !changingKey, let identity = root(id, .reader), grant.root.matches(identity) else {
                throw ExaError.disabled
            }
        }
        generation += 1
        try update { $0.grants[id]?.agents = enabled }
    }

    private static func valid(_ key: String) -> Bool {
        (1...512).contains(key.utf8.count) && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    public func replaceKey(with value: String?) async throws {
        guard !changingKey else { throw ExaError.key }
        let key = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key, !Self.valid(key) { throw ExaError.key }
        changingKey = true
        generation += 1
        defer { changingKey = false }
        // Disconnect first so a failed replacement cannot transfer grants to another key.
        if key != nil || !storageFailed {
            try update {
                $0.hasKey = false
                $0.grants.removeAll()
            }
        }
        do { try await keys.replace(with: key) } catch {
            if key == nil, !storageFailed { try update { $0.hasKey = true } }
            throw ExaError.key
        }
        if key != nil { try update { $0.hasKey = true } }
    }

    public func eligible(for id: UUID, search: Bool) -> Bool {
        hasKey && !changingKey && !storageFailed && enabled(for: id)
            && estimatedMills + (search ? ExaRequest.searchMills : ExaRequest.previewMills) <= limitCents * 10
    }

    private func authorize(_ id: UUID, _ requester: ResearchRequester) throws {
        guard !storageFailed else { throw ExaError.storage }
        guard hasKey, !changingKey, let grant = state.grants[id],
              requester.isReader || grant.agents,
              let identity = root(id, requester), grant.root.matches(identity) else { throw ExaError.disabled }
    }

    private func run(_ operation: ExaRequest, id: UUID, requester: ResearchRequester) async throws -> [ResearchSource] {
        try authorize(id, requester)
        guard estimatedMills + operation.mills <= limitCents * 10 else { throw ExaError.budget }
        let version = generation
        let server = agentGeneration
        try Task.checkCancellation()
        if case let .preview(url) = operation {
            guard url.query == nil, url.fragment == nil, NativeArticleExtractor.isEligiblePublicURL(url) else {
                throw ExaError.invalidRequest
            }
            do { try await client.checkAddresses(url) } catch { throw ExaError.invalidRequest }
        }
        guard let key = try? await keys.load(), Self.valid(key) else { throw ExaError.key }
        try Task.checkCancellation()
        guard generation == version, requester.isReader || server == agentGeneration else { throw ExaError.disabled }
        try authorize(id, requester)
        let request = try operation.request(key: key, requester: requester)
        let period = month
        let estimate = (state.month == period ? state.mills : 0) + operation.mills
        guard estimate <= limitCents * 10 else { throw ExaError.budget }
        try update {
            $0.month = period
            $0.mills = estimate
        }
        let sources = try await client.perform(request)
        try Task.checkCancellation()
        guard generation == version, requester.isReader || server == agentGeneration else { throw ExaError.disabled }
        try authorize(id, requester)
        return sources
    }

    public func search(query: String, libraryID: UUID, requester: ResearchRequester) async throws -> [ResearchSource] {
        try await run(.search(query), id: libraryID, requester: requester)
    }

    public func preview(url: URL, libraryID: UUID) async throws -> ResearchSource {
        guard let source = try await run(.preview(url), id: libraryID, requester: .reader).first,
              source.url == url, !source.excerpts.isEmpty else { throw ExaError.unavailable }
        return source
    }
}
