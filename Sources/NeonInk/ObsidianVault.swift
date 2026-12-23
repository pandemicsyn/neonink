import Darwin
import Foundation
import NeonInkCore
import NeonInkKit

enum ObsidianRegistry {
    @concurrent static func locations() async -> [VaultLocation] {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return [] }
        let registry = support.appending(path: "obsidian/obsidian.json")
        var info = stat()
        guard lstat(registry.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size < 4_194_304,
              let data = try? Data(contentsOf: registry) else { return [] }
        return VaultLocation.labels(for: suggestions(from: data))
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

    var root: URL?
    var existingRoot: URL?
    var libraryContext: String?
    var existingIdentity: LibraryRootIdentity?
    var childIdentity: FilesystemIdentity?
    var childExcluded = false
    private(set) var firstRequired: (path: String, reveal: URL)?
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
        var preview = VaultPreview(root: LibraryFileSystem.canonicalDirectoryURL(for: url))
        let library: LibraryRecord
        switch WorkspaceLibraries.validate(url, among: libraries) {
        case .unavailable:
            preview.problem = "This folder is unavailable. Check its location or browse to another folder."
            return preview
        case .overlap(let overlap):
            preview.destination = .existing(overlap)
            library = overlap.existingLibrary
            preview.existingRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
            if let existingRoot = preview.existingRoot {
                let peers = libraries.filter { $0.id != library.id && $0.displayName == library.displayName }
                let roots = [existingRoot] + peers.map(\.rootURL)
                preview.libraryContext = VaultLocation.labels(for: roots).first?.context
            }
            guard let live = LibraryRootIdentity.capture(at: library.rootURL), library.rootIdentity?.matches(live) != false else {
                return VaultPreview(problem: "“\(library.displayName)” is unavailable or has changed. Cancel, then choose Reconnect Folder from the library’s sidebar menu.")
            }
            preview.existingIdentity = live
            if case .insideExisting(_, let path) = overlap {
                var ancestor = ""
                for part in path.unicodeScalars.split(separator: "/") {
                    ancestor += (ancestor.isEmpty ? "" : "/") + String(part)
                    if LibraryFileSystem.isPathExcluded(relativePath: ancestor, exclusions: library.exclusions, isDirectory: true) {
                        preview.childExcluded = true
                        return preview
                    }
                }
                guard let root = preview.root, isLocal(root), let identity = LibraryFileSystem.filesystemIdentity(of: root) else {
                    preview.problem = "Make this folder available in Finder, then check again."
                    return preview
                }
                preview.childIdentity = identity
                return preview
            }
            guard case .exactDuplicate = overlap else { return preview }
            guard isLocal(library.rootURL) else {
                preview.problem = "Make this folder available in Finder, then check again."
                return preview
            }
        case .available(let root):
            guard let identity = LibraryFileSystem.filesystemIdentity(of: root), isLocal(root) else {
                return VaultPreview(root: root, problem: "Make this folder available in Finder, then check again.")
            }
            preview.root = root
            preview.destination = .add(root, identity)
            library = LibraryRecord(displayName: root.lastPathComponent, rootPath: root.path)
        }

        let result = LibraryFileSystem.scanLibrary(library) { file, path, values, excluded in
            if values.isRegularFile == true, file.lastPathComponent.hasPrefix("."), file.pathExtension == "icloud" {
                let original = String(file.deletingPathExtension().lastPathComponent.dropFirst())
                let parent = (path as NSString).deletingLastPathComponent
                let restored = (parent as NSString).appendingPathComponent(original)
                if !LibraryFileSystem.isPathExcluded(relativePath: restored, exclusions: library.exclusions) {
                    preview.recordUnavailable(restored, directory: false, reveal: file.deletingLastPathComponent())
                }
                return false
            }
            if excluded {
                if values.isDirectory == true { preview.excluded.append(path) }
                return false
            }
            guard isLocal(file) else {
                preview.recordUnavailable(path, directory: values.isDirectory == true && values.isPackage != true, reveal: file)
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

    private mutating func recordUnavailable(_ path: String, directory: Bool, reveal: URL) {
        if directory || DocumentFormat.from(fileExtension: (path as NSString).pathExtension) != nil {
            if firstRequired.map({ path < $0.path }) ?? true { firstRequired = (path, reveal) }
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
        guard root == previous.root, existingIdentity == previous.existingIdentity,
              childIdentity == previous.childIdentity, childExcluded == previous.childExcluded,
              problem == previous.problem, excluded == previous.excluded, unavailable == previous.unavailable else { return false }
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

    var attention: String {
        if unavailable.count == 1 {
            return unavailable[0].lowercased().hasSuffix(".md") ? "1 note needs attention" : "1 item needs attention"
        }
        return "\(unavailable.count) items need attention"
    }

    func retryAnnouncement(after previous: VaultPreview) -> String? {
        if let problem { return problem == previous.problem ? nil : problem }
        if !unavailable.isEmpty {
            guard previous.problem != nil || unavailable != previous.unavailable else { return nil }
            return attention + ". " + unavailable[0]
        }
        if previous.problem != nil || !previous.unavailable.isEmpty {
            if case .existing = destination { return "Ready to open the existing library." }
            if case .add = destination { return "Ready to add this library." }
        }
        return attachments == previous.attachments ? nil : "Optional files pending: \(attachments.count)"
    }

    @MainActor func selectableChild(in store: AppStore) -> String? {
        guard case .existing(.insideExisting(let library, let path)) = destination,
              childIdentity != nil, let snapshot = store.latestSnapshotsByLibrary[library.id],
              snapshot.scannedRootIdentity == existingIdentity?.filesystemIdentity,
              snapshot.folders.contains(path) else { return nil }
        return path
    }

    @MainActor func open(in store: AppStore) -> Bool {
        switch destination {
        case .add(let root, let identity):
            guard LibraryFileSystem.filesystemIdentity(of: root) == identity else { return false }
            return store.addLibrary(url: root) != nil
        case .existing(let overlap):
            let library = overlap.existingLibrary
            guard let active = store.libraries.first(where: { $0.id == library.id }),
                  active.rootPath == library.rootPath, active.exclusions == library.exclusions,
                  active.rootIdentity == library.rootIdentity, let existingIdentity,
                  LibraryRootIdentity.capture(at: library.rootURL) == existingIdentity else { return false }
            if let path = selectableChild(in: store) {
                guard let root, LibraryFileSystem.filesystemIdentity(of: root) == childIdentity else { return false }
                store.listFilterQuery = ""
                store.expandDestination(libraryID: library.id, directory: path)
                store.selectSidebar(.folder(libraryID: library.id, relativePath: path))
                store.vaultFolderReveal = DocumentID(libraryID: library.id, relativePath: path)
            } else {
                store.selectSidebar(.library(library.id))
            }
            return true
        case nil: return false
        }
    }
}

/// Compare neighboring reversed paths so even a large registry needs no filesystem lookups.
struct VaultLocation: Identifiable {
    let id: URL
    let context: String

    /// A macOS List can announce the row label without its full path value.
    var accessibilityLabel: String {
        context.isEmpty ? id.lastPathComponent : "\(id.lastPathComponent), \(context)"
    }

    static func labels(for urls: [URL]) -> [VaultLocation] {
        let parts = urls.map { Array($0.pathComponents.reversed()) }
        let order = parts.indices.sorted { parts[$0].lexicographicallyPrecedes(parts[$1]) }
        var lengths = Array(repeating: 2, count: urls.count)
        for (a, b) in zip(order, order.dropFirst()) {
            let shared = zip(parts[a], parts[b]).prefix { $0 == $1 }.count
            lengths[a] = max(lengths[a], shared + 1)
            lengths[b] = max(lengths[b], shared + 1)
        }
        // A unique child can still have a parent whose name is ambiguous in the list.
        var depthByRoot: [[String]: Int] = [:]
        for index in urls.indices { depthByRoot[parts[index]] = lengths[index] }
        return urls.indices.map { index in
            let parentDepth = depthByRoot[Array(parts[index].dropFirst())] ?? 1
            let context = parts[index].prefix(max(lengths[index], parentDepth + 1)).dropFirst().reversed().joined(separator: " › ")
            return VaultLocation(id: urls[index], context: context)
        }
    }
}
