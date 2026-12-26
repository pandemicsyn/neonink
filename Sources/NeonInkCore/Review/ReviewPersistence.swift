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

    var submittedRevision: String?
    var submittedGeneration: UInt64?
    var submittedAt: Date?
    var submissionMetadata: ReviewSubmissionMetadata?
    var isAutomaticSubmission: Bool

    var firstSeenAt: Date
    var lastSeenAt: Date
    var lastChangedAt: Date?
    var renamedFrom: DocumentID?
    var lastRenamedAt: Date?
    var deletedAt: Date?
    var excludedAt: Date?

    var retainedSource: PersistedRetainedSource?
    var retainedSourceUnavailableReason: RetainedSourceUnavailableReason?

    init(
        id: DocumentID,
        title: String,
        format: DocumentFormat,
        fileSize: Int64,
        modifiedAt: Date?,
        filesystemIdentity: PersistedFilesystemIdentity?,
        presence: ReviewDocumentPresence,
        origin: ReviewDocumentOrigin,
        inboxReason: ReviewInboxReason?,
        currentRevision: String,
        previousRevision: String?,
        baselineRevision: String?,
        revisionGeneration: UInt64,
        lastReadRevision: String?,
        lastReadGeneration: UInt64?,
        lastReadAt: Date?,
        lastReviewedRevision: String?,
        lastReviewedGeneration: UInt64?,
        lastReviewedAt: Date?,
        lastReviewRequestedRevision: String?,
        lastReviewRequestedGeneration: UInt64?,
        lastReviewRequestedAt: Date?,
        submittedRevision: String? = nil,
        submittedGeneration: UInt64? = nil,
        submittedAt: Date? = nil,
        submissionMetadata: ReviewSubmissionMetadata? = nil,
        isAutomaticSubmission: Bool = false,
        firstSeenAt: Date,
        lastSeenAt: Date,
        lastChangedAt: Date?,
        renamedFrom: DocumentID?,
        lastRenamedAt: Date?,
        deletedAt: Date?,
        excludedAt: Date?,
        retainedSource: PersistedRetainedSource?,
        retainedSourceUnavailableReason: RetainedSourceUnavailableReason?
    ) {
        self.id = id
        self.title = title
        self.format = format
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.filesystemIdentity = filesystemIdentity
        self.presence = presence
        self.origin = origin
        self.inboxReason = inboxReason
        self.currentRevision = currentRevision
        self.previousRevision = previousRevision
        self.baselineRevision = baselineRevision
        self.revisionGeneration = revisionGeneration
        self.lastReadRevision = lastReadRevision
        self.lastReadGeneration = lastReadGeneration
        self.lastReadAt = lastReadAt
        self.lastReviewedRevision = lastReviewedRevision
        self.lastReviewedGeneration = lastReviewedGeneration
        self.lastReviewedAt = lastReviewedAt
        self.lastReviewRequestedRevision = lastReviewRequestedRevision
        self.lastReviewRequestedGeneration = lastReviewRequestedGeneration
        self.lastReviewRequestedAt = lastReviewRequestedAt
        self.submittedRevision = submittedRevision
        self.submittedGeneration = submittedGeneration
        self.submittedAt = submittedAt
        self.submissionMetadata = submissionMetadata.flatMap { $0.isEmpty ? nil : $0 }
        self.isAutomaticSubmission = isAutomaticSubmission
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
        self.lastChangedAt = lastChangedAt
        self.renamedFrom = renamedFrom
        self.lastRenamedAt = lastRenamedAt
        self.deletedAt = deletedAt
        self.excludedAt = excludedAt
        self.retainedSource = retainedSource
        self.retainedSourceUnavailableReason = retainedSourceUnavailableReason
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(DocumentID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.fileSize = try container.decode(Int64.self, forKey: .fileSize)
        self.modifiedAt = try container.decodeIfPresent(Date.self, forKey: .modifiedAt)
        self.filesystemIdentity = try container.decodeIfPresent(
            PersistedFilesystemIdentity.self,
            forKey: .filesystemIdentity
        )
        self.presence = try container.decode(ReviewDocumentPresence.self, forKey: .presence)
        self.origin = try container.decode(ReviewDocumentOrigin.self, forKey: .origin)
        self.inboxReason = try container.decodeIfPresent(ReviewInboxReason.self, forKey: .inboxReason)

        self.currentRevision = try container.decode(String.self, forKey: .currentRevision)
        self.previousRevision = try container.decodeIfPresent(String.self, forKey: .previousRevision)
        self.baselineRevision = try container.decodeIfPresent(String.self, forKey: .baselineRevision)
        self.revisionGeneration = try container.decode(UInt64.self, forKey: .revisionGeneration)

        self.lastReadRevision = try container.decodeIfPresent(String.self, forKey: .lastReadRevision)
        self.lastReadGeneration = try container.decodeIfPresent(UInt64.self, forKey: .lastReadGeneration)
        self.lastReadAt = try container.decodeIfPresent(Date.self, forKey: .lastReadAt)
        self.lastReviewedRevision = try container.decodeIfPresent(String.self, forKey: .lastReviewedRevision)
        self.lastReviewedGeneration = try container.decodeIfPresent(UInt64.self, forKey: .lastReviewedGeneration)
        self.lastReviewedAt = try container.decodeIfPresent(Date.self, forKey: .lastReviewedAt)
        self.lastReviewRequestedRevision = try container.decodeIfPresent(
            String.self,
            forKey: .lastReviewRequestedRevision
        )
        self.lastReviewRequestedGeneration = try container.decodeIfPresent(
            UInt64.self,
            forKey: .lastReviewRequestedGeneration
        )
        self.lastReviewRequestedAt = try container.decodeIfPresent(Date.self, forKey: .lastReviewRequestedAt)

        self.submittedRevision = try container.decodeIfPresent(String.self, forKey: .submittedRevision)
        self.submittedGeneration = try container.decodeIfPresent(UInt64.self, forKey: .submittedGeneration)
        self.submittedAt = try container.decodeIfPresent(Date.self, forKey: .submittedAt)
        self.submissionMetadata = try container
            .decodeIfPresent(ReviewSubmissionMetadata.self, forKey: .submissionMetadata)
            .flatMap { $0.isEmpty ? nil : $0 }
        self.isAutomaticSubmission = try container.decodeIfPresent(Bool.self, forKey: .isAutomaticSubmission) ?? false

        self.firstSeenAt = try container.decode(Date.self, forKey: .firstSeenAt)
        self.lastSeenAt = try container.decode(Date.self, forKey: .lastSeenAt)
        self.lastChangedAt = try container.decodeIfPresent(Date.self, forKey: .lastChangedAt)
        self.renamedFrom = try container.decodeIfPresent(DocumentID.self, forKey: .renamedFrom)
        self.lastRenamedAt = try container.decodeIfPresent(Date.self, forKey: .lastRenamedAt)
        self.deletedAt = try container.decodeIfPresent(Date.self, forKey: .deletedAt)
        self.excludedAt = try container.decodeIfPresent(Date.self, forKey: .excludedAt)

        self.retainedSource = try container.decodeIfPresent(PersistedRetainedSource.self, forKey: .retainedSource)
        self.retainedSourceUnavailableReason = try container.decodeIfPresent(
            RetainedSourceUnavailableReason.self,
            forKey: .retainedSourceUnavailableReason
        )

        // Upgrade legacy records persisted before agent-submission-only Inbox membership:
        // - Preserve existing explicit `request_review` submissions (except stale requests on
        //   already-deleted or recreated files).
        // - Drop legacy generic filesystem backlog (`hasPostBaselineActivity` without an explicit
        //   request) back to `.baseline` while preserving reader history, retained snapshots,
        //   and prior review receipts.
        if self.submittedRevision == nil {
            if let legacyRequestedRevision = self.lastReviewRequestedRevision {
                let matchesCurrentRequest = legacyRequestedRevision == self.currentRevision
                    && self.lastReviewRequestedGeneration == self.revisionGeneration
                if self.presence == .deleted || (self.inboxReason == .recreated && !matchesCurrentRequest) {
                    self.clearSubmission()
                } else {
                    let resolvedGeneration = self.lastReviewRequestedGeneration
                        ?? (legacyRequestedRevision == self.currentRevision ? self.revisionGeneration : 0)
                    self.submittedRevision = legacyRequestedRevision
                    self.submittedGeneration = resolvedGeneration
                    self.submittedAt = self.lastReviewRequestedAt
                    self.lastReviewRequestedGeneration = resolvedGeneration
                    self.isAutomaticSubmission = false
                    self.inboxReason = .reviewRequested
                }
            } else {
                self.clearSubmission()
            }
        } else {
            let resolvedGeneration = self.submittedGeneration
                ?? (self.submittedRevision == self.currentRevision ? self.revisionGeneration : 0)
            self.submittedGeneration = resolvedGeneration
            if self.lastReviewRequestedRevision == nil {
                self.lastReviewRequestedRevision = self.submittedRevision
                self.lastReviewRequestedGeneration = resolvedGeneration
                self.lastReviewRequestedAt = self.submittedAt
            }
        }
    }

    var hasSubmission: Bool {
        submittedRevision != nil && submittedGeneration != nil
    }

    var isCurrentRevisionRead: Bool {
        lastReadRevision == currentRevision && lastReadGeneration == revisionGeneration
    }

    var isCurrentRevisionReviewed: Bool {
        lastReviewedRevision == currentRevision && lastReviewedGeneration == revisionGeneration
    }

    var isCurrentRevisionSubmitted: Bool {
        guard let submittedRevision, let submittedGeneration else { return false }
        return submittedRevision == currentRevision && submittedGeneration == revisionGeneration
    }

    var isCurrentRevisionReviewRequested: Bool {
        guard hasSubmission, !isAutomaticSubmission else { return false }
        return isCurrentRevisionSubmitted
    }

    var isModifiedSinceSubmission: Bool {
        hasSubmission && !isCurrentRevisionSubmitted
    }

    /// `true` when the active submission has been reviewed at its exact `(revision, generation)`
    /// or superseded by a review recorded at a strictly newer generation (for example, legacy
    /// pre-submission-only state where an explicit request at gen 0 was later edited and reviewed
    /// at gen 1). An older review (`lastReviewedGeneration < submittedGeneration`) never satisfies
    /// a newer submission, even when content reverts to the same revision hash.
    var isSubmissionReviewed: Bool {
        guard let submittedRevision, let submittedGeneration,
              let lastReviewedRevision, let lastReviewedGeneration else {
            return false
        }
        if lastReviewedGeneration > submittedGeneration {
            return true
        }
        return lastReviewedRevision == submittedRevision && lastReviewedGeneration == submittedGeneration
    }

    var status: ReviewRevisionStatus {
        guard hasSubmission else {
            return .baseline
        }
        if isSubmissionReviewed {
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

    mutating func clearSubmission() {
        submittedRevision = nil
        submittedGeneration = nil
        submittedAt = nil
        submissionMetadata = nil
        isAutomaticSubmission = false
        lastReviewRequestedRevision = nil
        lastReviewRequestedGeneration = nil
        lastReviewRequestedAt = nil
        inboxReason = nil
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
            inboxReason: hasSubmission ? inboxReason : nil,
            currentRevision: currentRevision,
            previousRevision: previousRevision,
            baselineRevision: baselineRevision,
            revisionGeneration: revisionGeneration,
            lastReadRevision: lastReadRevision,
            lastReadAt: lastReadAt,
            lastReviewedRevision: lastReviewedRevision,
            lastReviewedAt: lastReviewedAt,
            lastReviewRequestedRevision: hasSubmission ? (submittedRevision ?? lastReviewRequestedRevision) : nil,
            lastReviewRequestedAt: hasSubmission ? (submittedAt ?? lastReviewRequestedAt) : nil,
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
            status: status,
            submissionMetadata: hasSubmission ? submissionMetadata : nil,
            isModifiedSinceSubmission: isModifiedSinceSubmission,
            isAutomaticSubmission: hasSubmission ? isAutomaticSubmission : false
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

    /// Also returns the file, if it holds exactly this state and a later change to it can be recognized.
    func loadState() throws -> (store: PersistedReviewStore, file: DocumentFileStat?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stateFileURL.path) else {
            return (PersistedReviewStore(), nil)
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
        var repaired = false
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
                repaired = true
                decoded.libraries[libKey] = library
            }
        }

        pruneOrphanSnapshots(keeping: referencedFiles)
        return (decoded, repaired ? nil : DocumentFileStat.verifiable(at: stateFileURL, holding: data))
    }

    func saveState(_ store: PersistedReviewStore) throws -> DocumentFileStat? {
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
        encoder.outputFormatting = [.sortedKeys]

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
        return DocumentFileStat.verifiable(at: stateFileURL, holding: data)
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
