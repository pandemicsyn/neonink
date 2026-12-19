import Foundation

public struct AppStateSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var libraries: [LibraryRecord]
    public var selectedSidebar: SidebarSelection
    public var currentDocument: DocumentID?
    public var appearance: AppearancePreferences
    /// Persisted cold-start library revision baselines stored strictly outside user libraries.
    public var libraryBaselines: [UUID: LibraryBaseline]

    public init(
        schemaVersion: Int = AppStateSnapshot.currentSchemaVersion,
        libraries: [LibraryRecord] = [],
        selectedSidebar: SidebarSelection = .allLibraries,
        currentDocument: DocumentID? = nil,
        appearance: AppearancePreferences = .default,
        libraryBaselines: [UUID: LibraryBaseline] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.libraries = libraries
        self.selectedSidebar = selectedSidebar
        self.currentDocument = currentDocument
        self.appearance = appearance
        self.libraryBaselines = libraryBaselines
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case libraries
        case selectedSidebar
        case currentDocument
        case appearance
        case libraryBaselines
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.libraries = try container.decodeIfPresent([LibraryRecord].self, forKey: .libraries) ?? []
        self.selectedSidebar = try container.decodeIfPresent(SidebarSelection.self, forKey: .selectedSidebar) ?? .allLibraries
        self.currentDocument = try container.decodeIfPresent(DocumentID.self, forKey: .currentDocument)
        self.appearance = try container.decodeIfPresent(AppearancePreferences.self, forKey: .appearance) ?? .default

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
        try container.encode(selectedSidebar, forKey: .selectedSidebar)
        try container.encodeIfPresent(currentDocument, forKey: .currentDocument)
        try container.encode(appearance, forKey: .appearance)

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

public final class PersistenceStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL? = nil) {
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

    public func load() -> AppStateSnapshot {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(AppStateSnapshot.self, from: data) else {
            return AppStateSnapshot()
        }
        return decoded
    }

    public func save(_ snapshot: AppStateSnapshot) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
    }
}
