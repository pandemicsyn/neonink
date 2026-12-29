import Darwin
import Foundation

/// Local history of committed agent edits. Attribution is supplied by the client.
public struct AgentEdit: Codable, Identifiable, Equatable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case create, update, move
    }

    public let id: UUID
    public let libraryID: UUID
    public let path: String
    public let operation: Operation
    public let previousRevision: String?
    public internal(set) var previousPath: String?
    public let resultingRevision: String
    public let timestamp: Date
    public let metadata: ReviewSubmissionMetadata?
    /// The file this edit left behind. Missing in history from earlier versions.
    var savedFile: SavedFile?

    struct SavedFile: Codable, Equatable, Sendable {
        let fileNumber: UInt64
        let version: DocumentFileVersion
    }

    /// Whether the file was saved again after this edit, even if its bytes match. This can only
    /// rule the edit out. It says nothing about who made the later save.
    package func wasSavedOver(by document: DocumentSnapshot) -> Bool {
        guard let savedFile, let current = document.fileVersion, let identity = document.filesystemIdentity else { return false }
        let saved = savedFile.version
        // Downloading an iCloud file again can change its number and counters. Its date stays.
        if !document.isUbiquitous, saved.hasWriteGeneration, current.hasWriteGeneration {
            // A volume can get another device number when it reconnects. Tags, dates and moves
            // leave these counters alone.
            return savedFile.fileNumber != identity.fileNumber
                || saved.inodeGeneration != current.inodeGeneration
                || saved.writeGeneration != current.writeGeneration
        }
        // Without a usable counter, file numbers may not last either. Some volumes round dates to two seconds.
        return abs(saved.modifiedAt.timeIntervalSince(current.modifiedAt)) > 2
    }
}

/// Retains the last 1,000 edits across libraries. A missing or malformed snapshot starts empty.
/// Observe didChange in the embedded server process, then reload records off the main actor.
/// An agent save posts it while holding its document lock, so observers must return without writing files.
public struct AgentEditStore: Sendable {
    public static let didChange = Notification.Name("NeonInk.AgentEditStore.didChange")
    // Serialize local writers before acquiring the cross-process file lock.
    private static let writer = NSLock()
    private static let limit = 1000
    private static let maxBytes = 8 * 1024 * 1024
    private let access: MCPAccessStore
    public let fileURL: URL

    public init(stateURL: URL) {
        access = MCPAccessStore(stateURL: stateURL)
        fileURL = access.accessFileURL.deletingLastPathComponent().appendingPathComponent("activity.json")
    }

    /// Oldest first. Atomic replacement lets readers take a snapshot without blocking a writer.
    public func records() throws -> [AgentEdit] {
        guard let directory = try AppStateFileStorage.openBaseDirectory(at: fileURL.deletingLastPathComponent(), createIfMissing: false) else { return [] }
        defer { close(directory) }
        return try load(directory)
    }

    private func load(_ directory: Int32) throws -> [AgentEdit] {
        do {
            guard let file = try AppStateFileStorage.readBoundedRegularFile(
                inDirectoryFD: directory, name: fileURL.lastPathComponent, fullPath: fileURL.path, maxBytes: Self.maxBytes
            ) else { return [] }
            return try JSONDecoder().decode([AgentEdit].self, from: file.data)
        } catch is DecodingError {
            return []
        } catch AppStateFileStorageError.exceedsLimit {
            return []
        }
    }

    /// `library` is the record the write was authorized against, including its verified folder identity.
    package func append(_ result: DocumentWriteResult, in library: LibraryRecord, metadata: ReviewSubmissionMetadata?) throws {
        var record = AgentEdit(id: UUID(), libraryID: result.libraryID, path: result.path,
                               operation: result.operation == .create ? .create : .update,
                               previousRevision: result.previousRevision, resultingRevision: result.revision,
                               timestamp: Date(), metadata: metadata)
        if let identity = result.filesystemIdentity, let version = result.fileVersion {
            record.savedFile = .init(fileNumber: identity.fileNumber, version: version)
        }
        try append(record, in: library)
    }

    func appendMove(_ request: MCPMoveDocumentRequest, source: DocumentSnapshot, in library: LibraryRecord) throws {
        var record = AgentEdit(
            id: UUID(), libraryID: library.id, path: request.destinationPath, operation: .move,
            previousRevision: request.expectedRevision, previousPath: request.path,
            resultingRevision: request.expectedRevision, timestamp: Date(), metadata: request.meta
        )
        if let identity = source.filesystemIdentity, let version = source.fileVersion {
            record.savedFile = .init(fileNumber: identity.fileNumber, version: version)
        }
        try append(record, in: library)
    }

    private func append(_ record: AgentEdit, in library: LibraryRecord) throws {
        try update { records in
            // Removal and folder replacement save the registration, then clear records under this lock.
            // Checking here keeps a delayed writer from restoring the old folder's history.
            guard record.libraryID == library.id, try access.isRegistered(library) else { return false }
            records.append(record)
            return true
        }
    }

    public func removeLibrary(_ id: UUID) throws {
        // Without this folder there are no grants or edits, so there is nothing to clear.
        guard let directory = try AppStateFileStorage.openBaseDirectory(at: fileURL.deletingLastPathComponent(), createIfMissing: false) else { return }
        close(directory)
        try update { records in
            let count = records.count
            records.removeAll { $0.libraryID == id }
            return records.count != count
        }
    }

    private func update(_ mutate: (inout [AgentEdit]) throws -> Bool) throws {
        if try Self.writer.withLock({ try withFileLock(mutate) }) {
            NotificationCenter.default.post(name: Self.didChange, object: fileURL)
        }
    }

    private func withFileLock(_ mutate: (inout [AgentEdit]) throws -> Bool) throws -> Bool {
        guard let directory = try AppStateFileStorage.openBaseDirectory(at: fileURL.deletingLastPathComponent(), createIfMissing: true) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { close(directory) }
        var lock: Int32
        repeat {
            lock = openat(directory, "activity.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_EXLOCK, 0o600)
        } while lock < 0 && errno == EINTR
        guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(lock) }

        var info = stat()
        guard fstat(lock, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileWriteUnknown)
        }
        var records = try load(directory)
        guard try mutate(&records) else { return false }
        let data = try JSONEncoder().encode(records.suffix(Self.limit))
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try AppStateFileStorage.writeAtomically(data: data, inDirectoryFD: directory, targetName: fileURL.lastPathComponent,
                                                targetPath: fileURL.path, noClobber: false, operation: "save agent activity")
        return true
    }
}
