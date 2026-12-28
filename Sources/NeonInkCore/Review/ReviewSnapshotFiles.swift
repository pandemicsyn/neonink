import Darwin
import Foundation

/// Retained text stays out of the database. Resolve snapshot names only under a pinned,
/// non-following directory and never recursively remove anything found there.
struct ReviewSnapshotFiles {
    let directory: URL
    /// Keep the SQLite store's sweep disjoint from snapshots belonging to an
    /// earlier Inbox, even if a caller injects that same storage directory.
    var snapshots: URL { directory.appendingPathComponent("retained", isDirectory: true) }

    static func isSnapshot(_ name: String) -> Bool {
        name.hasSuffix(".utf8") && AppStateFileStorage.isCanonicalUUIDString(String(name.dropLast(5)))
    }

    private static func isTemporary(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return false }
        let parts = name.dropFirst().dropLast(4).split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[1] == "utf8"
            && AppStateFileStorage.isCanonicalUUIDString(String(parts[0]))
            && AppStateFileStorage.isCanonicalUUIDString(String(parts[2]))
    }

    func open(create: Bool) throws -> Int32? {
        do {
            guard let base = try AppStateFileStorage.openBaseDirectory(at: directory, createIfMissing: false) else {
                if create { throw POSIXError(.ENOENT) }
                return nil
            }
            defer { Darwin.close(base) }
            return try AppStateFileStorage.openChildDirectory(
                parentFD: base, name: snapshots.lastPathComponent, fullPath: snapshots.path, createIfMissing: create
            )
        } catch {
            throw ReviewStoreError.fileAccess(error, operation: "open snapshots", url: snapshots)
        }
    }

    func write(_ data: Data, fileName: String) throws {
        guard Self.isSnapshot(fileName), let folder = try open(create: true) else {
            throw ReviewStoreError.storageIOFailure(operation: "create snapshot", path: snapshots.path,
                                                    underlyingDescription: "Couldn’t create the saved version.")
        }
        defer { Darwin.close(folder) }
        do {
            try AppStateFileStorage.writeAtomically(data: data, inDirectoryFD: folder, targetName: fileName,
                                                    targetPath: snapshots.appendingPathComponent(fileName).path,
                                                    noClobber: true, operation: "save last-read snapshot")
        } catch {
            throw ReviewStoreError.fileAccess(error, operation: "save snapshot", url: snapshots)
        }
    }

    func read(_ source: PersistedRetainedSource) -> String? {
        guard Self.isSnapshot(source.fileName), let folder = try? open(create: false) else { return nil }
        defer { Darwin.close(folder) }
        guard let file = try? AppStateFileStorage.readBoundedRegularFile(
            inDirectoryFD: folder, name: source.fileName, fullPath: snapshots.path, maxBytes: source.byteCount
        ), file.data.count == source.byteCount, DocumentRevisionHasher.sha256Hex(data: file.data) == source.digest else { return nil }
        return String(data: file.data, encoding: .utf8)
    }

    func remove(_ names: Set<String>) {
        guard !names.isEmpty, let folder = try? open(create: false) else { return }
        defer { Darwin.close(folder) }
        for name in names where Self.isSnapshot(name) {
            AppStateFileStorage.unlinkRegularFile(named: name, inDirectoryFD: folder)
        }
    }

    /// Called under the SQLite write lock so an independent opener cannot collect a
    /// newly staged file before its reference is committed.
    func sweep(in folder: Int32, keeping names: Set<String>) {
        let orphans = AppStateFileStorage.listRegularFileCandidates(inDirectoryFD: folder) {
            Self.isTemporary($0) || (Self.isSnapshot($0) && !names.contains($0))
        }
        for name in orphans { AppStateFileStorage.unlinkRegularFile(named: name, inDirectoryFD: folder) }
    }
}
