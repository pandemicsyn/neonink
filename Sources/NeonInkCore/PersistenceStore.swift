import Darwin
import Foundation
import os

public enum PersistenceLoadResult: Equatable, Sendable {
    case loaded(AppStateSnapshot)
    case missing
    case invalid
}

public struct AppStateSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var libraries: [LibraryRecord]
    package var pendingLibraryRemovals: Set<UUID> = []
    public var selectedSidebar: SidebarSelection
    package var savedSearches: [SavedSearch] = []
    private struct Entry: Decodable {
        let search: SavedSearch?
        init(from decoder: Decoder) { search = try? SavedSearch(from: decoder) }
    }

    package var favorites: [DocumentID: DocumentFavorite] = [:]
    public var currentDocument: DocumentID?
    package var currentMarkdownMode: String?
    public var pinnedInspector: String?
    public var appearance: AppearancePreferences
    /// Persisted cold-start library revision baselines stored strictly outside user libraries.
    public var libraryBaselines: [UUID: LibraryBaseline]
    /// Absent in states saved before the welcome tour was introduced.
    public var welcomeCompleted: Bool?
    /// Latest app version that launched with this state file.
    public var lastSeenAppVersion: String?
    /// App version awaiting a one-time sidebar What's New prompt (cleared when opened or dismissed).
    public var pendingWhatsNewVersion: String?

    public init(
        schemaVersion: Int = AppStateSnapshot.currentSchemaVersion,
        libraries: [LibraryRecord] = [],
        selectedSidebar: SidebarSelection = .allLibraries,
        currentDocument: DocumentID? = nil,
        pinnedInspector: String? = nil,
        appearance: AppearancePreferences = .default,
        libraryBaselines: [UUID: LibraryBaseline] = [:],
        welcomeCompleted: Bool? = nil,
        lastSeenAppVersion: String? = nil,
        pendingWhatsNewVersion: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.libraries = libraries
        self.selectedSidebar = selectedSidebar
        self.currentDocument = currentDocument
        self.pinnedInspector = pinnedInspector
        self.appearance = appearance
        self.libraryBaselines = libraryBaselines
        self.welcomeCompleted = welcomeCompleted
        self.lastSeenAppVersion = lastSeenAppVersion
        self.pendingWhatsNewVersion = pendingWhatsNewVersion
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case libraries
        case pendingLibraryRemovals
        case selectedSidebar
        case savedSearches, selectedCollection
        case favorites
        case currentDocument
        case currentMarkdownMode
        case pinnedInspector
        case appearance
        case libraryBaselines
        case welcomeCompleted
        case lastSeenAppVersion
        case pendingWhatsNewVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.libraries = try container.decodeIfPresent([LibraryRecord].self, forKey: .libraries) ?? []
        pendingLibraryRemovals = try container.decodeIfPresent(Set<UUID>.self, forKey: .pendingLibraryRemovals) ?? []
        self.selectedSidebar = try container.decodeIfPresent(SidebarSelection.self, forKey: .selectedSidebar) ?? .allLibraries
        if let entries = try? container.decode([Entry].self, forKey: .savedSearches) {
            var seen = Set<UUID>()
            for entry in entries {
                guard var search = entry.search else { continue }
                search.name = search.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if search.valid(among: savedSearches), seen.insert(search.id).inserted { savedSearches.append(search) }
            }
        }
        if let id = try? container.decode(UUID.self, forKey: .selectedCollection), savedSearches.contains(where: { $0.id == id }) {
            selectedSidebar = .collection(id)
        }
        if case .collection(let id) = selectedSidebar, !savedSearches.contains(where: { $0.id == id }) {
            selectedSidebar = .allLibraries
        }
        favorites = (try? container.decode([DocumentID: DocumentFavorite].self, forKey: .favorites)) ?? [:]
        self.currentDocument = try container.decodeIfPresent(DocumentID.self, forKey: .currentDocument)
        currentMarkdownMode = try? container.decode(String.self, forKey: .currentMarkdownMode)
        self.pinnedInspector = try container.decodeIfPresent(String.self, forKey: .pinnedInspector)
        self.appearance = try container.decodeIfPresent(AppearancePreferences.self, forKey: .appearance) ?? .default
        self.welcomeCompleted = try container.decodeIfPresent(Bool.self, forKey: .welcomeCompleted)
        self.lastSeenAppVersion = try container.decodeIfPresent(String.self, forKey: .lastSeenAppVersion)
        self.pendingWhatsNewVersion = try container.decodeIfPresent(String.self, forKey: .pendingWhatsNewVersion)

        if let rawBaselines = try container.decodeIfPresent([String: LibraryBaseline].self, forKey: .libraryBaselines) {
            var decoded: [UUID: LibraryBaseline] = [:]
            decoded.reserveCapacity(rawBaselines.count)
            for (rawKey, baseline) in rawBaselines {
                if let uuid = UUID(uuidString: rawKey) {
                    decoded[uuid] = baseline
                } else {
                    decoded[baseline.libraryID] = baseline
                }
            }
            self.libraryBaselines = decoded
        } else {
            self.libraryBaselines = [:]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(libraries, forKey: .libraries)
        if !pendingLibraryRemovals.isEmpty { try container.encode(pendingLibraryRemovals, forKey: .pendingLibraryRemovals) }
        if case .collection(let id) = selectedSidebar {
            // Earlier versions reject the entire workspace on an unfamiliar sidebar case.
            try container.encode(SidebarSelection.allLibraries, forKey: .selectedSidebar)
            try container.encode(id, forKey: .selectedCollection)
        } else {
            try container.encode(selectedSidebar, forKey: .selectedSidebar)
        }
        if !savedSearches.isEmpty { try container.encode(savedSearches, forKey: .savedSearches) }
        if !favorites.isEmpty { try container.encode(favorites, forKey: .favorites) }
        try container.encodeIfPresent(currentDocument, forKey: .currentDocument)
        try container.encodeIfPresent(currentMarkdownMode, forKey: .currentMarkdownMode)
        try container.encodeIfPresent(pinnedInspector, forKey: .pinnedInspector)
        try container.encode(appearance, forKey: .appearance)
        try container.encodeIfPresent(welcomeCompleted, forKey: .welcomeCompleted)
        try container.encodeIfPresent(lastSeenAppVersion, forKey: .lastSeenAppVersion)
        try container.encodeIfPresent(pendingWhatsNewVersion, forKey: .pendingWhatsNewVersion)

        if !libraryBaselines.isEmpty {
            var stringKeyed: [String: LibraryBaseline] = [:]
            stringKeyed.reserveCapacity(libraryBaselines.count)
            for (id, baseline) in libraryBaselines {
                stringKeyed[id.uuidString] = baseline
            }
            try container.encode(stringKeyed, forKey: .libraryBaselines)
        }
    }
}

/// A whole `state.json`, validated and decoded in one pass. Authorization and cleanup never act on
/// just the readable part of a damaged file. Reading preferences the snapshot replaces with a
/// default, such as Favorites, are the exception.
struct ValidatedState: Decodable {
    let snapshot: AppStateSnapshot

    private enum CodingKeys: CodingKey { case schemaVersion, libraries }

    static func accepts(_ snapshot: AppStateSnapshot) -> Bool {
        (1...AppStateSnapshot.currentSchemaVersion).contains(snapshot.schemaVersion)
            && Set(snapshot.libraries.map(\.id)).count == snapshot.libraries.count
            && snapshot.pendingLibraryRemovals.isDisjoint(with: snapshot.libraries.map(\.id))
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        _ = try container.nestedUnkeyedContainer(forKey: .libraries)
        let version = container.contains(.schemaVersion) ? try container.decode(Int.self, forKey: .schemaVersion) : 1
        snapshot = try AppStateSnapshot(from: decoder)
        guard (1...AppStateSnapshot.currentSchemaVersion).contains(version), Self.accepts(snapshot) else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unsupported app state."))
        }
    }
}

public final class PersistenceStore: Sendable {
    public let fileURL: URL
    /// What this process last read or wrote, and the file it left behind.
    private let current = OSAllocatedUnfairLock(initialState: (snapshot: AppStateSnapshot, file: DocumentFileStat)?.none)

    private let beforeRememberingForTesting: (@Sendable () -> Void)?

    public convenience init(fileURL: URL? = nil) {
        self.init(fileURL: fileURL, beforeRememberingForTesting: nil)
    }

    init(fileURL: URL?, beforeRememberingForTesting: (@Sendable () -> Void)?) {
        self.beforeRememberingForTesting = beforeRememberingForTesting
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("NeonInk", isDirectory: true)
                .appendingPathComponent("state.json", isDirectory: false)
        }
    }

    /// Durable storage directory for `ReviewInboxStore` co-located beside `state.json`,
    /// strictly outside any user library folder.
    public var reviewStorageDirectoryURL: URL {
        fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("Review", isDirectory: true)
            .standardizedFileURL
    }

    /// Disposable, rebuildable SQLite FTS5 search & backlinks database co-located beside `state.json`,
    /// strictly outside any user library folder and independent of `Review/` and `state.json`.
    public var searchDatabaseURL: URL {
        fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("search.sqlite", isDirectory: false)
            .standardizedFileURL
    }

    /// Strictly loads `state.json`, distinguishing a validly persisted snapshot from a missing file
    /// or an invalid/unreadable/non-regular file.
    public func loadResult() -> PersistenceLoadResult {
        var st = stat()
        if Darwin.lstat(fileURL.path, &st) != 0 {
            return errno == ENOENT ? .missing : .invalid
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .invalid
        }

        guard let data = try? Data(contentsOf: fileURL) else {
            return .invalid
        }

        guard let decoded = try? JSONDecoder().decode(ValidatedState.self, from: data).snapshot else {
            return .invalid
        }

        remember(decoded, data: data)
        return .loaded(decoded)
    }

    /// Another process can replace the file while this one decodes or saves. Pair the snapshot with
    /// the file only when its bytes are still there.
    private func remember(_ snapshot: AppStateSnapshot, data: Data) {
        beforeRememberingForTesting?()
        let file = ValidatedState.accepts(snapshot) ? DocumentFileStat.verifiable(at: fileURL, holding: data) : nil
        current.withLock { $0 = file.map { (snapshot, $0) } }
    }

    private var unchanged: (snapshot: AppStateSnapshot, file: DocumentFileStat)? {
        guard let known = current.withLock({ $0 }), known.file == DocumentFileStat.verifiable(at: fileURL) else { return nil }
        return known
    }

    /// Libraries in `state.json` if it is still the file this process last read or wrote.
    public var unchangedLibraries: [LibraryRecord]? { unchanged?.snapshot.libraries }

    /// Libraries in a valid `state.json` right now, or nil if it is missing or unreadable.
    /// Decodes the file only when something else changed it.
    public func registeredLibraries() -> [LibraryRecord]? {
        if let unchangedLibraries { return unchangedLibraries }
        guard case .loaded(let snapshot) = loadResult() else { return nil }
        return snapshot.libraries
    }

    public func load() -> AppStateSnapshot {
        guard case .loaded(let snapshot) = loadResult() else { return AppStateSnapshot() }
        return snapshot
    }

    /// Check before opening stores. Empty directories and lock files can predate the first save.
    package func launchState() -> PersistenceLoadResult {
        let result = loadResult()
        guard result == .missing else { return result }
        let base = fileURL.deletingLastPathComponent()
        for path in ["Review/state.json", "RevisionReview/state.json", "Annotations/Private/notes.json",
                     "Annotations/Shared/threads.json", "MCP/access.json"] {
            var info = stat()
            if Darwin.lstat(base.appendingPathComponent(path).path, &info) == 0 || errno != ENOENT { return .invalid }
        }
        for path in ["Drafts", "MCP/ReviewQueue/pending", "MCP/ReviewQueue/acknowledged", "Review/snapshots", "RevisionReview/snapshots"] {
            do {
                let entries = try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent(path).path)
                if entries.contains(where: { !$0.hasPrefix(".") || $0.hasPrefix(".draft.") }) { return .invalid }
            } catch CocoaError.fileReadNoSuchFile {
                continue
            } catch {
                return .invalid
            }
        }
        return .missing
    }

    package func hasPendingRemoval(_ id: UUID) -> Bool {
        if let unchanged { return unchanged.snapshot.pendingLibraryRemovals.contains(id) }
        guard case .loaded(let saved) = loadResult() else { return false }
        return saved.pendingLibraryRemovals.contains(id)
    }

    public func save(_ snapshot: AppStateSnapshot) throws {
        // Baselines make this file large. Launch saves it repeatedly on the main actor, usually unchanged.
        if let known = unchanged, known.snapshot == snapshot {
            beforeRememberingForTesting?()
            // Keep the newer copy. It shares storage with the next save, which makes comparing baselines
            // cheap. Another save may have landed since, so only touch the entry just compared.
            current.withLock { if $0?.file == known.file { $0?.snapshot = snapshot } }
            return
        }
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
        remember(snapshot, data: data)
    }
}
