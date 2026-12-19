import Foundation

// MARK: - Internal Codable Schema

struct PersistedFilesystemIdentity: Codable, Equatable, Hashable, Sendable {
    var systemNumber: UInt64
    var fileNumber: UInt64

    init(_ identity: FilesystemIdentity) {
        self.systemNumber = identity.systemNumber
        self.fileNumber = identity.fileNumber
    }

    var filesystemIdentity: FilesystemIdentity {
        FilesystemIdentity(systemNumber: systemNumber, fileNumber: fileNumber)
    }
}

struct PersistedRetainedSource: Codable, Equatable, Hashable, Sendable {
    var revision: String
    var fileName: String
    var byteCount: Int
    var capturedAt: Date

    var metadata: RetainedSourceMetadata {
        RetainedSourceMetadata(revision: revision, byteCount: byteCount, capturedAt: capturedAt)
    }
}

struct PersistedDocumentRecord: Codable, Equatable, Sendable {
    var id: DocumentID
    var title: String
    var format: DocumentFormat
    var fileSize: Int64
    var modifiedAt: Date?
    var filesystemIdentity: PersistedFilesystemIdentity?
    var presence: ReviewDocumentPresence
    var origin: ReviewDocumentOrigin
    var inboxReason: ReviewInboxReason?
    var hasPostBaselineActivity: Bool

    var currentRevision: String
    var previousRevision: String?
    var baselineRevision: String?
    var revisionGeneration: UInt64

    var lastReadRevision: String?
    var lastReadGeneration: UInt64?
    var lastReadAt: Date?
    var lastReviewedRevision: String?
    var lastReviewedGeneration: UInt64?
    var lastReviewedAt: Date?
    var lastReviewRequestedRevision: String?
    var lastReviewRequestedGeneration: UInt64?
    var lastReviewRequestedAt: Date?

    var firstSeenAt: Date
    var lastSeenAt: Date
    var lastChangedAt: Date?
    var renamedFrom: DocumentID?
    var lastRenamedAt: Date?
    var deletedAt: Date?
    var excludedAt: Date?

    var retainedSource: PersistedRetainedSource?
    var retainedSourceUnavailableReason: RetainedSourceUnavailableReason?

    var isCurrentRevisionRead: Bool {
        lastReadRevision == currentRevision && lastReadGeneration == revisionGeneration
    }

    var isCurrentRevisionReviewed: Bool {
        lastReviewedRevision == currentRevision && lastReviewedGeneration == revisionGeneration
    }

    var isCurrentRevisionReviewRequested: Bool {
        lastReviewRequestedRevision == currentRevision && lastReviewRequestedGeneration == revisionGeneration
    }

    var status: ReviewRevisionStatus {
        if !hasPostBaselineActivity {
            return .baseline
        }
        if isCurrentRevisionReviewed {
            return .reviewed
        }
        if isCurrentRevisionRead {
            return .readPendingReview
        }
        return .unread
    }

    var isPendingInInbox: Bool {
        presence == .present && (status == .unread || status == .readPendingReview)
    }

    func toPublicState() -> ReviewDocumentState {
        ReviewDocumentState(
            id: id,
            title: title,
            format: format,
            fileSize: fileSize,
            modifiedAt: modifiedAt,
            filesystemIdentity: filesystemIdentity?.filesystemIdentity,
            presence: presence,
            origin: origin,
            inboxReason: inboxReason,
            currentRevision: currentRevision,
            previousRevision: previousRevision,
            baselineRevision: baselineRevision,
            revisionGeneration: revisionGeneration,
            lastReadRevision: lastReadRevision,
            lastReadAt: lastReadAt,
            lastReviewedRevision: lastReviewedRevision,
            lastReviewedAt: lastReviewedAt,
            lastReviewRequestedRevision: lastReviewRequestedRevision,
            lastReviewRequestedAt: lastReviewRequestedAt,
            firstSeenAt: firstSeenAt,
            lastSeenAt: lastSeenAt,
            lastChangedAt: lastChangedAt,
            renamedFrom: renamedFrom,
            lastRenamedAt: lastRenamedAt,
            deletedAt: deletedAt,
            excludedAt: excludedAt,
            retainedReadSource: retainedSource?.metadata,
            retainedSourceUnavailableReason: retainedSourceUnavailableReason,
            isCurrentRevisionRead: isCurrentRevisionRead,
            isCurrentRevisionReviewed: isCurrentRevisionReviewed,
            isCurrentRevisionReviewRequested: isCurrentRevisionReviewRequested,
            status: status
        )
    }
}

struct PersistedLibraryRecord: Codable, Equatable, Sendable {
    var libraryID: UUID
    var isBaselined: Bool
    var connectionState: ReviewLibraryConnectionState
    var baselineEstablishedAt: Date?
    var lastReconciledAt: Date?
    var documents: [String: PersistedDocumentRecord]

    init(
        libraryID: UUID,
        isBaselined: Bool = false,
        connectionState: ReviewLibraryConnectionState = .connected,
        baselineEstablishedAt: Date? = nil,
        lastReconciledAt: Date? = nil,
        documents: [String: PersistedDocumentRecord] = [:]
    ) {
        self.libraryID = libraryID
        self.isBaselined = isBaselined
        self.connectionState = connectionState
        self.baselineEstablishedAt = baselineEstablishedAt
        self.lastReconciledAt = lastReconciledAt
        self.documents = documents
    }
}

struct PersistedReviewStore: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var libraries: [String: PersistedLibraryRecord]
    var history: [ReviewHistoryEvent]

    init(
        schemaVersion: Int = PersistedReviewStore.currentSchemaVersion,
        libraries: [String: PersistedLibraryRecord] = [:],
        history: [ReviewHistoryEvent] = []
    ) {
        self.schemaVersion = schemaVersion
        self.libraries = libraries
        self.history = history
    }

    func libraryKey(for libraryID: UUID) -> String {
        libraryID.uuidString
    }
}

private struct SchemaVersionProbe: Decodable {
    let schemaVersion: Int
}

// MARK: - Storage Engine

struct ReviewStorageEngine: Sendable {
    let storageDirectoryURL: URL
    let stateFileURL: URL
    let snapshotsDirectoryURL: URL

    init(storageDirectoryURL: URL) {
        let standardized = storageDirectoryURL.standardizedFileURL
        self.storageDirectoryURL = standardized
        self.stateFileURL = standardized.appendingPathComponent("state.json", isDirectory: false)
        self.snapshotsDirectoryURL = standardized.appendingPathComponent("snapshots", isDirectory: true)
    }

    func loadState() throws -> PersistedReviewStore {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stateFileURL.path) else {
            return PersistedReviewStore()
        }

        let data: Data
        do {
            data = try Data(contentsOf: stateFileURL)
        } catch {
            throw ReviewStoreError.storageIOFailure(
                operation: "read state",
                path: stateFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        let decoder = JSONDecoder()
        if let probe = try? decoder.decode(SchemaVersionProbe.self, from: data),
           probe.schemaVersion > PersistedReviewStore.currentSchemaVersion || probe.schemaVersion < 1 {
            throw ReviewStoreError.unsupportedSchemaVersion(
                found: probe.schemaVersion,
                supported: PersistedReviewStore.currentSchemaVersion
            )
        }

        var decoded: PersistedReviewStore
        do {
            decoded = try decoder.decode(PersistedReviewStore.self, from: data)
        } catch {
            throw ReviewStoreError.corruptedStateFile(
                path: stateFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        if decoded.schemaVersion > PersistedReviewStore.currentSchemaVersion || decoded.schemaVersion < 1 {
            throw ReviewStoreError.unsupportedSchemaVersion(
                found: decoded.schemaVersion,
                supported: PersistedReviewStore.currentSchemaVersion
            )
        }

        // Verify referenced snapshots exist on disk and prune orphaned snapshot files.
        var referencedFiles = Set<String>()
        for (libKey, var library) in decoded.libraries {
            var changed = false
            for (relPath, var doc) in library.documents {
                if let retained = doc.retainedSource {
                    if let url = snapshotURL(for: retained.fileName), fm.fileExists(atPath: url.path) {
                        referencedFiles.insert(retained.fileName)
                    } else {
                        doc.retainedSource = nil
                        doc.retainedSourceUnavailableReason = .missingFromStorage
                        library.documents[relPath] = doc
                        changed = true
                    }
                }
            }
            if changed {
                decoded.libraries[libKey] = library
            }
        }

        pruneOrphanSnapshots(keeping: referencedFiles)
        return decoded
    }

    func saveState(_ store: PersistedReviewStore) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw ReviewStoreError.storageIOFailure(
                operation: "create storage directory",
                path: storageDirectoryURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let data: Data
        do {
            data = try encoder.encode(store)
        } catch {
            throw ReviewStoreError.storageIOFailure(
                operation: "encode state",
                path: stateFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        do {
            try data.write(to: stateFileURL, options: .atomic)
        } catch {
            throw ReviewStoreError.storageIOFailure(
                operation: "write state",
                path: stateFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }
    }

    func writeSnapshotText(_ text: String) throws -> (fileName: String, byteCount: Int) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: snapshotsDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw ReviewStoreError.storageIOFailure(
                operation: "create snapshots directory",
                path: snapshotsDirectoryURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        let fileName = "\(UUID().uuidString).utf8"
        guard let url = snapshotURL(for: fileName) else {
            throw ReviewStoreError.storageIOFailure(
                operation: "resolve snapshot path",
                path: snapshotsDirectoryURL.path,
                underlyingDescription: "Invalid snapshot filename."
            )
        }

        let data = Data(text.utf8)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw ReviewStoreError.storageIOFailure(
                operation: "write snapshot",
                path: url.path,
                underlyingDescription: error.localizedDescription
            )
        }
        return (fileName, data.count)
    }

    func readSnapshotText(fileName: String) -> String? {
        guard let url = snapshotURL(for: fileName),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    func deleteSnapshotFiles(_ fileNames: [String]) {
        let fm = FileManager.default
        for fileName in fileNames {
            guard let url = snapshotURL(for: fileName) else { continue }
            try? fm.removeItem(at: url)
        }
    }

    func pruneOrphanSnapshots(keeping referencedFileNames: Set<String>) {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: snapshotsDirectoryURL.path) else {
            return
        }
        for name in contents where !referencedFileNames.contains(name) {
            guard let url = snapshotURL(for: name) else { continue }
            try? fm.removeItem(at: url)
        }
    }

    private func snapshotURL(for fileName: String) -> URL? {
        guard !fileName.isEmpty,
              fileName != ".",
              fileName != "..",
              !fileName.contains("/"),
              !fileName.contains("\\") else {
            return nil
        }
        return snapshotsDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
    }
}

// MARK: - Exclusion Matcher

enum ReviewExclusionMatcher {
    static func matches(relativePath: String, exclusions: [String]) -> Bool {
        LibraryFileSystem.isPathExcluded(relativePath: relativePath, exclusions: exclusions)
    }
}
