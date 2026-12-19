import Foundation

public struct AppStateSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var libraries: [LibraryRecord]
    public var selectedSidebar: SidebarSelection
    public var currentDocument: DocumentID?
    public var appearance: AppearancePreferences

    public init(
        schemaVersion: Int = AppStateSnapshot.currentSchemaVersion,
        libraries: [LibraryRecord] = [],
        selectedSidebar: SidebarSelection = .allLibraries,
        currentDocument: DocumentID? = nil,
        appearance: AppearancePreferences = .default
    ) {
        self.schemaVersion = schemaVersion
        self.libraries = libraries
        self.selectedSidebar = selectedSidebar
        self.currentDocument = currentDocument
        self.appearance = appearance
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
