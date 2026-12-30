import Darwin
import Foundation
import os

public enum PersistenceLoadResult: Equatable, Sendable {
    case loaded(AppStateSnapshot)
    case missing
    case invalid
}

public struct AppStateSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = WorkspaceLocation.version

    public var schemaVersion: Int
    public var libraries: [LibraryRecord]
    package var workspaceMoves: [UUID: WorkspaceMoveReceipt] = [:]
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
    /// Absent in states saved before the welcome screen was introduced.
    public var welcomeCompleted: Bool?
    /// A fresh sample after a restore lives beside the original. Keep its ID even when hidden.
    package var sampleCopy: UUID?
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
        self.welcomeCompleted = welcomeCompleted
        self.lastSeenAppVersion = lastSeenAppVersion
        self.pendingWhatsNewVersion = pendingWhatsNewVersion
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case libraries
        case workspaceMoves
        case pendingLibraryRemovals
        case selectedSidebar
        case savedSearches
        case favorites
        case currentDocument
        case currentMarkdownMode
        case pinnedInspector
        case appearance
        case welcomeCompleted
        case sampleCopy
        case lastSeenAppVersion
        case pendingWhatsNewVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.currentSchemaVersion else {
            throw DecodingError.dataCorruptedError(forKey: .schemaVersion, in: container, debugDescription: "Unsupported workspace version.")
        }
        self.libraries = try container.decode([LibraryRecord].self, forKey: .libraries)
        workspaceMoves = try container.decodeIfPresent([UUID: WorkspaceMoveReceipt].self, forKey: .workspaceMoves) ?? [:]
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
        if case .collection(let id) = selectedSidebar, !savedSearches.contains(where: { $0.id == id }) {
            selectedSidebar = .allLibraries
        }
        favorites = (try? container.decode([DocumentID: DocumentFavorite].self, forKey: .favorites)) ?? [:]
        self.currentDocument = try container.decodeIfPresent(DocumentID.self, forKey: .currentDocument)
        currentMarkdownMode = try? container.decode(String.self, forKey: .currentMarkdownMode)
        self.pinnedInspector = try container.decodeIfPresent(String.self, forKey: .pinnedInspector)
        self.appearance = try container.decodeIfPresent(AppearancePreferences.self, forKey: .appearance) ?? .default
        self.welcomeCompleted = try container.decodeIfPresent(Bool.self, forKey: .welcomeCompleted)
        self.sampleCopy = try container.decodeIfPresent(UUID.self, forKey: .sampleCopy)
        self.lastSeenAppVersion = try container.decodeIfPresent(String.self, forKey: .lastSeenAppVersion)
        self.pendingWhatsNewVersion = try container.decodeIfPresent(String.self, forKey: .pendingWhatsNewVersion)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(libraries, forKey: .libraries)
        if !workspaceMoves.isEmpty { try container.encode(workspaceMoves, forKey: .workspaceMoves) }
        if !pendingLibraryRemovals.isEmpty { try container.encode(pendingLibraryRemovals, forKey: .pendingLibraryRemovals) }
        try container.encode(selectedSidebar, forKey: .selectedSidebar)
        if !savedSearches.isEmpty { try container.encode(savedSearches, forKey: .savedSearches) }
        if !favorites.isEmpty { try container.encode(favorites, forKey: .favorites) }
        try container.encodeIfPresent(currentDocument, forKey: .currentDocument)
        try container.encodeIfPresent(currentMarkdownMode, forKey: .currentMarkdownMode)
        try container.encodeIfPresent(pinnedInspector, forKey: .pinnedInspector)
        try container.encode(appearance, forKey: .appearance)
        try container.encodeIfPresent(welcomeCompleted, forKey: .welcomeCompleted)
        try container.encodeIfPresent(sampleCopy, forKey: .sampleCopy)
        try container.encodeIfPresent(lastSeenAppVersion, forKey: .lastSeenAppVersion)
        try container.encodeIfPresent(pendingWhatsNewVersion, forKey: .pendingWhatsNewVersion)
    }
}

/// A whole `state.json`, validated and decoded in one pass. Authorization and cleanup never act on
/// just the readable part of a damaged file. Reading preferences the snapshot replaces with a
/// default, such as Favorites, are the exception.
struct ValidatedState: Decodable {
    let snapshot: AppStateSnapshot

    static func accepts(_ snapshot: AppStateSnapshot) -> Bool {
        snapshot.schemaVersion == AppStateSnapshot.currentSchemaVersion
            && acceptsRegistrations(snapshot.libraries.lazy.map(\.id), pendingRemovals: snapshot.pendingLibraryRemovals)
    }

    static func acceptsRegistrations(_ ids: some Sequence<UUID>, pendingRemovals: Set<UUID>) -> Bool {
        var seen = Set<UUID>()
        return ids.allSatisfy { !pendingRemovals.contains($0) && seen.insert($0).inserted }
    }

    init(from decoder: Decoder) throws {
        snapshot = try AppStateSnapshot(from: decoder)
        guard Self.accepts(snapshot) else {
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
        self.fileURL = fileURL ?? WorkspaceLocation.stateURL()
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
        let databases = ["Review/review.sqlite", checkpointURL.lastPathComponent, positionsDatabaseURL.lastPathComponent]
        let records = databases.flatMap { name in ["", "-wal", "-shm", "-journal"].map { name + $0 } }
        for path in records + ["Review/state.json", "RevisionReview/state.json", "Annotations/Private/notes.json",
                               "Annotations/Shared/threads.json", "MCP/access.json", "MCP/activity.json"] {
            var info = stat()
            if Darwin.lstat(base.appendingPathComponent(path).path, &info) == 0 || errno != ENOENT { return .invalid }
        }
        for path in ["Drafts", "MCP/ReviewQueue/pending", "MCP/ReviewQueue/acknowledged", "Review/retained", "Review/snapshots", "RevisionReview/snapshots"] {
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
        if let known = unchanged, known.snapshot == snapshot {
            beforeRememberingForTesting?()
            // A concurrent save may have landed since. Only touch the entry just compared.
            current.withLock { if $0?.file == known.file { $0?.snapshot = snapshot } }
            return
        }
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        if snapshot.workspaceMoves.isEmpty {
            try data.write(to: fileURL, options: .atomic)
        } else {
            // A checkpoint may commit as soon as this write returns. Sync the
            // navigation receipt and its directory before SQLite advances.
            guard let directory = try AppStateFileStorage.openBaseDirectory(at: dir, createIfMissing: true) else {
                throw CocoaError(.fileWriteUnknown)
            }
            defer { Darwin.close(directory) }
            try AppStateFileStorage.writeAtomically(data: data, inDirectoryFD: directory, targetName: fileURL.lastPathComponent,
                                                    targetPath: fileURL.path, noClobber: false, operation: "Save moved note locations")
        }
        remember(snapshot, data: data)
    }
}
