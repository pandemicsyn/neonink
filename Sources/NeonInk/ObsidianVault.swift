import Darwin
import Foundation
import NeonInkCore
import NeonInkKit

enum ObsidianRegistry {
    @concurrent static func suggestions() async -> [URL] {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return [] }
        let registry = support.appending(path: "obsidian/obsidian.json")
        var info = stat()
        guard lstat(registry.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size < 4_194_304,
              let data = try? Data(contentsOf: registry) else { return [] }
        return suggestions(from: data)
    }

    /// Paths are hints only. Never resolve or enumerate a hint until the reader chooses it.
    static func suggestions(from data: Data) -> [URL] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["vaults"] as? [String: Any] else { return [] }
        var paths = Set<String>()
        for case let entry as [String: Any] in entries.values {
            guard let path = entry["path"] as? String, path.hasPrefix("/"),
                  !path.contains("\0"), !path.split(separator: "/").contains("..") else { continue }
            let components = path.split(separator: "/").filter { $0 != "." }
            guard !components.isEmpty else { continue }
            paths.insert("/" + components.joined(separator: "/"))
        }
        return paths.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { URL(filePath: $0, directoryHint: .isDirectory) }
    }
}

struct VaultPreview: Sendable {
    enum Destination: Sendable, Equatable {
        case add(URL, FilesystemIdentity)
        case existing(LibraryOverlap)
    }

    var destination: Destination?
    var problem: String?
    var markdown = 0
    var html = 0
    var excluded: [String] = []
    var attachments: [String] = []
    var unavailable: [String] = []

    @concurrent static func inspect(_ url: URL, libraries: [LibraryRecord]) async -> VaultPreview {
        inspectFolder(url, libraries: libraries)
    }

    static func inspectFolder(
        _ url: URL, libraries: [LibraryRecord], isLocal: @escaping (URL) -> Bool = locallyAvailable
    ) -> VaultPreview {
        var preview = VaultPreview()
        let library: LibraryRecord
        switch WorkspaceLibraries.validate(url, among: libraries) {
        case .unavailable:
            return VaultPreview(problem: "This folder is unavailable. Check its location or browse to another folder.")
        case .overlap(let overlap):
            preview.destination = .existing(overlap)
            library = overlap.existingLibrary
            guard case .exactDuplicate = overlap else { return preview }
            guard isLocal(library.rootURL) else {
                preview.problem = "Make this folder available in Finder, then check again."
                return preview
            }
        case .available(let root):
            guard let identity = LibraryFileSystem.filesystemIdentity(of: root), isLocal(root) else {
                return VaultPreview(problem: "Make this folder available in Finder, then check again.")
            }
            preview.destination = .add(root, identity)
            library = LibraryRecord(displayName: root.lastPathComponent, rootPath: root.path)
        }

        let result = LibraryFileSystem.scanLibrary(library) { file, path, values, excluded in
            if values.isRegularFile == true, file.lastPathComponent.hasPrefix("."), file.pathExtension == "icloud" {
                let original = String(file.deletingPathExtension().lastPathComponent.dropFirst())
                let parent = (path as NSString).deletingLastPathComponent
                let restored = (parent as NSString).appendingPathComponent(original)
                if !LibraryFileSystem.isPathExcluded(relativePath: restored, exclusions: library.exclusions) {
                    preview.recordUnavailable(restored, directory: false)
                }
                return false
            }
            if excluded {
                if values.isDirectory == true { preview.excluded.append(path) }
                return false
            }
            guard isLocal(file) else {
                preview.recordUnavailable(path, directory: values.isDirectory == true && values.isPackage != true)
                return false
            }
            return true
        }
        switch result {
        case .failure(let error):
            preview.problem = error.localizedDescription
        case .success(let items):
            preview.markdown = items.count { $0.format == .markdown }
            preview.html = items.count - preview.markdown
        }
        if case .add = preview.destination, preview.problem != nil || !preview.unavailable.isEmpty {
            preview.destination = nil
        }
        preview.attachments.sort()
        preview.excluded.sort()
        preview.unavailable.sort()
        return preview
    }

    private mutating func recordUnavailable(_ path: String, directory: Bool) {
        if directory || DocumentFormat.from(fileExtension: (path as NSString).pathExtension) != nil {
            unavailable.append(path)
        } else {
            attachments.append(path)
        }
    }

    private static func locallyAvailable(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
              FileManager.default.isReadableFile(atPath: url.path) else { return false }
        return (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus != .notDownloaded
    }

    /// Syncing optional files and reading positions cannot change the decision.
    func confirms(_ previous: VaultPreview) -> Bool {
        guard excluded == previous.excluded, unavailable == previous.unavailable else { return false }
        switch (destination, previous.destination) {
        case (.add, .add): return destination == previous.destination
        case (.existing(let current), .existing(let prior)):
            let a = current.existingLibrary
            let b = prior.existingLibrary
            guard a.id == b.id, a.rootPath == b.rootPath, a.rootIdentity == b.rootIdentity,
                  a.exclusions == b.exclusions else { return false }
            switch (current, prior) {
            case (.exactDuplicate, .exactDuplicate), (.enclosesExisting, .enclosesExisting): return true
            case (.insideExisting(_, let x), .insideExisting(_, let y)): return x == y
            default: return false
            }
        default: return false
        }
    }

    @MainActor func open(in store: AppStore) -> Bool {
        switch destination {
        case .add(let root, let identity):
            guard LibraryFileSystem.filesystemIdentity(of: root) == identity else { return false }
            return store.addLibrary(url: root) != nil
        case .existing(let overlap):
            guard store.libraries.contains(where: { $0.id == overlap.existingLibrary.id }) else { return false }
            store.selectSidebar(.library(overlap.existingLibrary.id))
            return true
        case nil: return false
        }
    }
}
