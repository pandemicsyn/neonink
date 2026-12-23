import Foundation
import NeonInkCore

struct BearConversionPlan: Sendable {
    struct Item: Identifiable, Sendable {
        let id: String
        let name: String
        let children: [Item]?

        static func tree(_ paths: [[String]], prefix: String = "") -> [Item] {
            Dictionary(grouping: paths, by: { $0[0] }).map { name, group in
                let path = prefix + name
                let children = group[0].count == 1 ? nil : tree(group.map { Array($0.dropFirst()) }, prefix: path + "/")
                return Item(id: path, name: name, children: children)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    let source: URL
    let skipped: String
    let snapshot: BearImport.Preview
    let items: [Item]
    let warnings: [String]
    let noteCount: Int
    let attachmentCount: Int

    enum Problem: LocalizedError {
        case overlap, invalidName, registration(URL, FilesystemIdentity)
        var errorDescription: String? {
            switch self {
            case .overlap: "Choose a location outside your existing libraries so the new notes stay private."
            case .invalidName: "Use a folder name up to 255 bytes without slashes, colons, control characters or a leading period."
            case .registration(let url, _): "Your notes were saved at \(url.path). Make sure the folder is still there and retry opening it."
            }
        }
    }

    private static func validate(_ destination: URL, libraries: [LibraryRecord]) throws {
        guard !libraries.isEmpty else { return }
        // The new leaf doesn't exist yet. Check ancestors by identity as well
        // as path so a moved library or alternate casing can't expose the copy.
        var roots = Set(libraries.compactMap { $0.rootIdentity?.filesystemIdentity })
        roots.formUnion(libraries.compactMap { LibraryFileSystem.filesystemIdentity(of: $0.rootURL) })
        var ancestor = destination
        while ancestor.pathComponents.count > 1 {
            ancestor.deleteLastPathComponent()
            if let id = LibraryFileSystem.filesystemIdentity(of: ancestor), roots.contains(id) {
                throw Problem.overlap
            }
        }
        guard LibraryFileSystem.detectOverlap(candidateURL: destination, existingLibraries: libraries) == nil else {
            throw Problem.overlap
        }
    }

    @concurrent static func prepare(source: URL, parent: URL, name: String, archived: Bool, trashed: Bool,
                                    libraries: [LibraryRecord]) async throws -> Self {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.unicodeScalars.first != ".", !name.unicodeScalars.contains("/"), BearImport.safe(name) else { throw Problem.invalidName }
        let destination = parent.appending(path: name, directoryHint: .isDirectory)
        try validate(destination, libraries: libraries)
        let snapshot = try BearImport.preview(source: source, destination: destination, includeArchived: archived, includeTrashed: trashed)
        try Task.checkCancellation()
        let paths = snapshot.paths
        let count = snapshot.notes.count(where: { $0.outputPath != nil })
        var warnings = snapshot.notes.filter(\.locked).map { "Locked · Unlock in Bear and export again — \($0.sourcePath)" }
        warnings += snapshot.warnings.compactMap { warning -> String? in
            return switch warning {
            case .ambiguous(let path, let target): "Multiple matches for \(target) in \(path)"
            case .missing(let path, let target): "Missing target \(target) in \(path)"
            case .checkAttachments(let path): "Check attachments in \(path)"
            case .omitted(let path):
                LibraryFileSystem.pathComponents(path).contains(where: { $0 == ".DS_Store" || $0.hasPrefix("._") || $0 == "__MACOSX" }) ? nil : "Skipped \(path)"
            case .renamed(let old, let new): "Renamed \(old) → \(new)"
            case .normalized(let old, let new): "Changed tag \(old) → \(new)"
            case .collision(let first, let second): "Tags will merge · \(first) and \(second)"
            }
        }
        let locked = snapshot.notes.count(where: \.locked)
        let trash = snapshot.notes.count { !$0.locked && $0.trashed && !trashed }
        let archive = snapshot.notes.count - count - locked - trash
        let skipped = "Skipped \(archive) archived · \(trash) trashed · \(locked) locked"
        return Self(source: source, skipped: skipped, snapshot: snapshot, items: Item.tree(paths.map(LibraryFileSystem.pathComponents)), warnings: warnings,
                    noteCount: count, attachmentCount: paths.count - count)
    }

    @concurrent private func publish(libraries: [LibraryRecord]) async throws -> FilesystemIdentity {
        try Self.validate(snapshot.destination, libraries: libraries)
        try Task.checkCancellation()
        return try snapshot.publish {
            try Self.validate(snapshot.destination, libraries: libraries)
        }
    }

    @MainActor func open(in store: AppStore) async throws -> LibraryRecord {
        let identity = try await publish(libraries: store.libraries)
        // Publication is final. Even a late cancellation must finish registration.
        return try register(in: store, identity: identity)
    }

    @MainActor func register(in store: AppStore, identity: FilesystemIdentity) throws -> LibraryRecord {
        guard LibraryFileSystem.filesystemIdentity(of: snapshot.destination) == identity,
              let library = store.addLibrary(url: snapshot.destination) else {
            throw Problem.registration(snapshot.destination, identity)
        }
        return library
    }

    static func message(_ error: Error) -> String {
        guard let failure = error as? BearImport.Failure else { return error.localizedDescription }
        switch failure {
        case .invalidEntry(let path): return "Couldn’t read \(path). Check the export and keep each Markdown note under 4 MiB."
        case .invalidSource: return "Check the export or try smaller batches. Allow up to 20,000 entries, 256 MiB total and 64 MiB per file."
        case .unsafePath: return "Check permissions and avoid linked files. Choose a location outside the export."
        case .write: return "Couldn’t save the notes. Check free space and folder permissions."
        case .conflict(let path): return "“\(path)” already exists. Choose another name or check for conflicting files in the export."
        case .cleanup(let stage): return "Check the unfinished folder \(stage) in the chosen location before trying again."
        case .emptySelection: return "No notes selected. Check the inclusion options or choose another export."
        }
    }
}
