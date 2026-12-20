import Darwin
import Foundation

// MARK: - Internal Codable Schema

struct PersistedBaselineSnapshot: Codable, Equatable, Hashable, Sendable {
    var fileName: String
    var byteCount: Int
    var contentSHA256: String
    var capturedAt: Date
}

struct PersistedReviewBaseline: Codable, Equatable, Hashable, Sendable {
    var authority: DocumentRevisionAuthority
    var format: DocumentFormat
    var trigger: RevisionBaselineTrigger
    var capturedAt: Date
    var snapshot: PersistedBaselineSnapshot?
    var snapshotUnavailableReason: RevisionBaselineSnapshotUnavailableReason?

    func metadata(for documentID: DocumentID) -> RevisionBaselineMetadata {
        RevisionBaselineMetadata(
            documentID: documentID,
            format: format,
            authority: authority,
            trigger: trigger,
            capturedAt: capturedAt,
            snapshotByteCount: snapshot?.byteCount,
            snapshotUnavailableReason: snapshotUnavailableReason
        )
    }
}

struct PersistedDocumentApproval: Codable, Equatable, Hashable, Sendable {
    var authority: DocumentRevisionAuthority
    var approvedBy: RevisionApprovalActor
    var approvedAt: Date

    func record(for documentID: DocumentID) -> RevisionApprovalRecord {
        RevisionApprovalRecord(
            documentID: documentID,
            authority: authority,
            approvedBy: approvedBy,
            approvedAt: approvedAt
        )
    }
}

struct PersistedDocumentReviewRecord: Codable, Equatable, Sendable {
    var documentID: DocumentID
    var format: DocumentFormat
    var lastObservedAuthority: DocumentRevisionAuthority?
    var isDeleted: Bool
    var deletedAt: Date?
    var baseline: PersistedReviewBaseline?
    var approval: PersistedDocumentApproval?

    init(
        documentID: DocumentID,
        format: DocumentFormat? = nil,
        lastObservedAuthority: DocumentRevisionAuthority? = nil,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        baseline: PersistedReviewBaseline? = nil,
        approval: PersistedDocumentApproval? = nil
    ) {
        self.documentID = documentID
        self.format = format ?? documentID.format
        self.lastObservedAuthority = lastObservedAuthority
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.baseline = baseline
        self.approval = approval
    }
}

struct PersistedLibraryReviewRecord: Codable, Equatable, Sendable {
    var libraryID: UUID
    var documents: [String: PersistedDocumentReviewRecord]

    init(libraryID: UUID, documents: [String: PersistedDocumentReviewRecord] = [:]) {
        self.libraryID = libraryID
        self.documents = documents
    }
}

struct PersistedRevisionReviewStore: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var libraries: [String: PersistedLibraryReviewRecord]

    init(
        schemaVersion: Int = PersistedRevisionReviewStore.currentSchemaVersion,
        libraries: [String: PersistedLibraryReviewRecord] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.libraries = libraries
    }

    func libraryKey(for libraryID: UUID) -> String {
        libraryID.uuidString
    }
}

private struct RevisionReviewSchemaProbe: Decodable {
    let schemaVersion: Int
}

enum SnapshotReadFailure: Error, Equatable, Sendable {
    case missing
    case corrupted
}

// MARK: - Isolated Storage Engine

struct RevisionReviewStorageEngine: Sendable {
    let stateURL: URL
    let storageDirectoryURL: URL
    let storeFileURL: URL
    let snapshotsDirectoryURL: URL

    init(stateURL: URL) {
        let standardizedStateURL = stateURL.standardizedFileURL
        let storageDir = standardizedStateURL
            .deletingLastPathComponent()
            .appendingPathComponent("RevisionReview", isDirectory: true)
            .standardizedFileURL

        self.stateURL = standardizedStateURL
        self.storageDirectoryURL = storageDir
        self.storeFileURL = storageDir.appendingPathComponent("state.json", isDirectory: false)
        self.snapshotsDirectoryURL = storageDir.appendingPathComponent("snapshots", isDirectory: true)
    }

    func loadState() throws -> PersistedRevisionReviewStore {
        var st = stat()
        if Darwin.lstat(storeFileURL.path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                return PersistedRevisionReviewStore()
            }
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "stat state",
                path: storeFileURL.path,
                underlyingDescription: String(cString: strerror(err))
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw RevisionReviewStoreError.corruptedStateFile(
                path: storeFileURL.path,
                underlyingDescription: "State path is not a regular file."
            )
        }

        let data: Data
        do {
            data = try Data(contentsOf: storeFileURL)
        } catch {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "read state",
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        let decoder = JSONDecoder()
        if let probe = try? decoder.decode(RevisionReviewSchemaProbe.self, from: data),
           probe.schemaVersion > PersistedRevisionReviewStore.currentSchemaVersion || probe.schemaVersion < 1 {
            throw RevisionReviewStoreError.unsupportedSchemaVersion(
                found: probe.schemaVersion,
                supported: PersistedRevisionReviewStore.currentSchemaVersion
            )
        }

        var decoded: PersistedRevisionReviewStore
        do {
            decoded = try decoder.decode(PersistedRevisionReviewStore.self, from: data)
        } catch {
            throw RevisionReviewStoreError.corruptedStateFile(
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        if decoded.schemaVersion > PersistedRevisionReviewStore.currentSchemaVersion || decoded.schemaVersion < 1 {
            throw RevisionReviewStoreError.unsupportedSchemaVersion(
                found: decoded.schemaVersion,
                supported: PersistedRevisionReviewStore.currentSchemaVersion
            )
        }

        // Validate integrity of persisted authorities and verify referenced baseline snapshots.
        var referencedFiles = Set<String>()
        for (libKey, var library) in decoded.libraries {
            var changed = false
            for (relPath, var doc) in library.documents {
                if let observed = doc.lastObservedAuthority, !observed.isValidRevision {
                    throw RevisionReviewStoreError.corruptedStateFile(
                        path: storeFileURL.path,
                        underlyingDescription: "Invalid persisted observed revision for \(relPath)."
                    )
                }
                if let approval = doc.approval, !approval.authority.isValidRevision {
                    throw RevisionReviewStoreError.corruptedStateFile(
                        path: storeFileURL.path,
                        underlyingDescription: "Invalid persisted approval revision for \(relPath)."
                    )
                }
                if var baseline = doc.baseline {
                    if !baseline.authority.isValidRevision {
                        throw RevisionReviewStoreError.corruptedStateFile(
                            path: storeFileURL.path,
                            underlyingDescription: "Invalid persisted baseline revision for \(relPath)."
                        )
                    }
                    if let snapshot = baseline.snapshot {
                        switch readVerifiedSnapshotText(
                            fileName: snapshot.fileName,
                            expectedSHA256: snapshot.contentSHA256
                        ) {
                        case .success:
                            referencedFiles.insert(snapshot.fileName)
                        case .failure(.missing):
                            baseline.snapshot = nil
                            baseline.snapshotUnavailableReason = .missingFromStorage
                            doc.baseline = baseline
                            library.documents[relPath] = doc
                            changed = true
                        case .failure(.corrupted):
                            baseline.snapshot = nil
                            baseline.snapshotUnavailableReason = .corruptedSnapshot
                            doc.baseline = baseline
                            library.documents[relPath] = doc
                            changed = true
                        }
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

    func saveState(_ store: PersistedRevisionReviewStore) throws {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: storageDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw RevisionReviewStoreError.storageIOFailure(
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
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "encode state",
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        do {
            try data.write(to: storeFileURL, options: .atomic)
        } catch {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "write state",
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }
    }

    func writeSnapshotText(_ text: String) throws -> (fileName: String, byteCount: Int, contentSHA256: String) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: snapshotsDirectoryURL, withIntermediateDirectories: true)
        } catch {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "create snapshots directory",
                path: snapshotsDirectoryURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        let fileName = "\(UUID().uuidString).utf8"
        guard let url = snapshotURL(for: fileName) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "resolve snapshot path",
                path: snapshotsDirectoryURL.path,
                underlyingDescription: "Invalid snapshot filename."
            )
        }

        let data = Data(text.utf8)
        let contentSHA256 = DocumentRevisionHasher.sha256Hex(data: data)

        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "write snapshot",
                path: url.path,
                underlyingDescription: error.localizedDescription
            )
        }

        return (fileName: fileName, byteCount: data.count, contentSHA256: contentSHA256)
    }

    func readVerifiedSnapshotText(
        fileName: String,
        expectedSHA256: String
    ) -> Result<String, SnapshotReadFailure> {
        guard let url = snapshotURL(for: fileName) else {
            return .failure(.corrupted)
        }

        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return .failure(.missing)
            }
            return .failure(.corrupted)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(.corrupted)
        }

        var data = Data()
        if st.st_size > 0 && st.st_size <= Int64(Int.max) {
            data.reserveCapacity(Int(st.st_size))
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let bytesRead: Int = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                while true {
                    let result = Darwin.read(fd, baseAddress, rawBuffer.count)
                    if result < 0 && errno == EINTR {
                        continue
                    }
                    return result
                }
            }
            if bytesRead < 0 {
                return .failure(.corrupted)
            }
            if bytesRead == 0 {
                break
            }
            data.append(buffer, count: bytesRead)
        }

        let actualSHA256 = DocumentRevisionHasher.sha256Hex(data: data)
        guard actualSHA256 == expectedSHA256 else {
            return .failure(.corrupted)
        }

        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(.corrupted)
        }
        return .success(text)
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
