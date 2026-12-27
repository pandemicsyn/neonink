import Darwin
import Foundation

// MARK: - Persisted Grant Schema

private struct PersistedMCPAccessGrant: Codable, Equatable, Sendable {
    var libraryID: UUID
    var level: MCPAccessLevel
    var boundRootPath: String
    var boundCanonicalRootPath: String
    var boundSystemNumber: UInt64
    var boundFileNumber: UInt64
    var updatedAt: Date
    var sharingID: UUID?
    var automaticReview: Bool?
}

private struct PersistedMCPAccessFile: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var grants: [String: PersistedMCPAccessGrant]

    init(
        schemaVersion: Int = PersistedMCPAccessFile.currentSchemaVersion,
        grants: [String: PersistedMCPAccessGrant] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.grants = grants
    }
}

private struct VerifiedDirectoryRoot: Equatable, Sendable {
    let normalizedRootPath: String
    let canonicalRootPath: String
    let identity: FilesystemIdentity
    let rootIdentity: LibraryRootIdentity
}

// MARK: - MCPAccessStore

/// Fail-closed per-library access store for the local MCP server and Mac app.
///
/// Every read/authorization check reloads persisted registered libraries from `stateURL` and
/// persisted grants from `<stateDir>/MCP/access.json`, validates root path and filesystem
/// identity bindings against disk, and strips app-only state before returning `LibraryRecord`s.
public struct MCPAccessStore: Sendable {
    public let stateURL: URL
    public let accessFileURL: URL

    public init(stateURL: URL) {
        let standardizedStateURL = stateURL.standardizedFileURL
        self.stateURL = standardizedStateURL
        self.accessFileURL = standardizedStateURL
            .deletingLastPathComponent()
            .appendingPathComponent("MCP", isDirectory: true)
            .appendingPathComponent("access.json", isDirectory: false)
            .standardizedFileURL
    }

    // MARK: - MCP Server Authorization APIs

    /// Returns all currently authorized shared libraries in persisted library order,
    /// with app-only state stripped (`bookmarkData`, `rootIdentity`, `lastDocumentPath`, `readingPositions`).
    public func sharedLibraries() throws -> [LibraryRecord] {
        try sharedLibraryGrants().map(\.library)
    }

    /// Returns all currently authorized shared libraries alongside their granted `MCPAccessLevel`.
    public func sharedLibraryGrants() throws -> [MCPSharedLibrary] {
        try sharedLibraryGrants(includeVerifiedIdentity: false)
    }

    package func sharedReadLibraries() throws -> [LibraryRecord] {
        try sharedLibraryGrants(includeVerifiedIdentity: true).map(\.library)
    }

    private func sharedLibraryGrants(includeVerifiedIdentity: Bool) throws -> [MCPSharedLibrary] {
        let registeredLibraries = try loadRegisteredLibraries()
        let grants = try loadGrants()
        guard !grants.isEmpty, !registeredLibraries.isEmpty else {
            return []
        }

        var shared: [MCPSharedLibrary] = []
        shared.reserveCapacity(grants.count)
        for library in registeredLibraries {
            guard let grant = grants[library.id],
                  grant.level.allowsRead,
                  let verified = verifyBoundRoot(for: library, against: grant) else {
                continue
            }
            shared.append(
                MCPSharedLibrary(
                    library: Self.sanitizedLibraryRecord(from: library, root: verified, includeVerifiedIdentity: includeVerifiedIdentity),
                    accessLevel: grant.level
                )
            )
        }
        return shared
    }

    /// Authorizes access to `libraryID`, rechecking persisted registration, grant level,
    /// root path binding, and live directory identity on disk.
    ///
    /// Fails closed on unknown libraries, private libraries, revoked grants, root swaps,
    /// offline directories, or corrupted state files without leaking private root metadata.
    public func authorize(libraryID: UUID, write: Bool) throws -> LibraryRecord {
        try authorize(libraryID: libraryID, write: write, includeVerifiedIdentity: false).library
    }

    /// Bind in-flight reads to the verified directory even for legacy registrations.
    package func authorizeRead(libraryID: UUID) throws -> LibraryRecord {
        try authorize(libraryID: libraryID, write: false, includeVerifiedIdentity: true).library
    }

    package func authorizeWrite(libraryID: UUID) throws -> LibraryRecord {
        try writeGrant(libraryID: libraryID).library
    }

    package func writeGrant(libraryID: UUID) throws -> (library: LibraryRecord, automaticReview: Bool) {
        try authorize(libraryID: libraryID, write: true, includeVerifiedIdentity: true)
    }

    private func authorize(libraryID: UUID, write: Bool, includeVerifiedIdentity: Bool) throws -> (library: LibraryRecord, automaticReview: Bool) {
        let registeredLibraries = try loadRegisteredLibraries()
        let grants = try loadGrants()

        guard let library = registeredLibraries.first(where: { $0.id == libraryID }),
              let grant = grants[libraryID],
              grant.level.allowsRead,
              let verified = verifyBoundRoot(for: library, against: grant) else {
            throw MCPAccessError.accessDenied
        }

        if write && !grant.level.allowsWrite {
            throw MCPAccessError.writeAccessRequired
        }

        let record = Self.sanitizedLibraryRecord(from: library, root: verified, includeVerifiedIdentity: includeVerifiedIdentity)
        return (record, grant.level.allowsWrite && grant.automaticReview == true)
    }

    /// Returns the effective verified `MCPAccessLevel` for `libraryID` (`.off` if unshared,
    /// unknown, offline, or root-mismatched). Throws if persisted state or grant files are invalid.
    public func accessLevel(for libraryID: UUID) throws -> MCPAccessLevel {
        let registeredLibraries = try loadRegisteredLibraries()
        let grants = try loadGrants()

        guard let library = registeredLibraries.first(where: { $0.id == libraryID }),
              let grant = grants[libraryID],
              grant.level.allowsRead,
              verifyBoundRoot(for: library, against: grant) != nil else {
            return .off
        }
        return grant.level
    }

    /// Identify one continuous sharing period, including grants written before
    /// sharing IDs existed. A revoke and re-share always creates a fresh ID.
    package func sharingID(for id: UUID) throws -> UUID? {
        guard let grant = try loadGrants()[id] else { return nil }
        return Self.sharingID(of: grant)
    }

    private static func sharingID(of grant: PersistedMCPAccessGrant) -> UUID { grant.sharingID ?? grant.libraryID }

    // MARK: - App Grant Management APIs

    /// Explicitly sets a library's MCP access level to `.off`, `.readOnly`, or `.readWrite`.
    ///
    /// Setting `.off` revokes any persisted grant for `libraryID`.
    /// Setting `.readOnly` or `.readWrite` binds the grant to the real persisted registered
    /// library in `stateURL` and its verified on-disk directory identity. When `expectedLibrary`
    /// is provided, the persisted registration in `stateURL` must match its `id`, `displayName`,
    /// normalized `rootPath`, and normalized `exclusions` or the grant fails closed. When the
    /// persisted or expected `LibraryRecord` carries a bound `rootIdentity`, the live directory
    /// must also match it or grant creation fails closed.
    public func setAccessLevel(
        _ level: MCPAccessLevel,
        for libraryID: UUID,
        matching expectedLibrary: LibraryRecord? = nil,
        automaticReview: Bool? = nil
    ) throws {
        if level == .off {
            try revokeAccess(for: libraryID)
            return
        }

        let registeredLibraries = try loadRegisteredLibraries()
        guard let library = registeredLibraries.first(where: { $0.id == libraryID }) else {
            throw MCPAccessError.accessDenied
        }

        if let expectedLibrary {
            guard Self.persistedRegistrationMatches(library, expected: expectedLibrary) else {
                throw MCPAccessError.invalidState
            }
        }

        guard let verifiedRoot = verifyLiveDirectoryRoot(for: library.rootPath),
              PinnedRootIdentityGuard.matchesBoundRootIdentity(
                  library.rootIdentity,
                  liveRootIdentity: verifiedRoot.rootIdentity
              ),
              PinnedRootIdentityGuard.matchesBoundRootIdentity(
                  expectedLibrary?.rootIdentity,
                  liveRootIdentity: verifiedRoot.rootIdentity
              ) else {
            throw MCPAccessError.accessDenied
        }

        var grants = try loadGrants()
        let previous = grants[libraryID]
        let keepAutomatic = previous.map {
            $0.level.allowsWrite && $0.automaticReview == true && verifyBoundRoot(for: library, against: $0) != nil
        } ?? false
        grants[libraryID] = PersistedMCPAccessGrant(
            libraryID: libraryID,
            level: level,
            boundRootPath: verifiedRoot.normalizedRootPath,
            boundCanonicalRootPath: verifiedRoot.canonicalRootPath,
            boundSystemNumber: verifiedRoot.identity.systemNumber,
            boundFileNumber: verifiedRoot.identity.fileNumber,
            updatedAt: Date(),
            sharingID: grants[libraryID].map { $0.sharingID ?? $0.libraryID } ?? UUID(),
            automaticReview: level.allowsWrite && (automaticReview ?? keepAutomatic) ? true : nil
        )
        try saveGrants(grants)
    }

    /// Revokes any persisted MCP grant for `libraryID`.
    ///
    /// Returns `true` if a non-`.off` grant was present and removed, or `false` if no grant
    /// existed for `libraryID`. Throws `.persistenceFailed` on OS read/write errors (where a
    /// grant may still remain active on disk) and `.invalidGrantState` when `access.json` is
    /// structurally corrupt/invalid (already fail-closed for all libraries).
    @discardableResult
    public func revokeAccess(for libraryID: UUID) throws -> Bool {
        var grants = try loadGrants(failIOAsPersistenceError: true)
        guard grants.removeValue(forKey: libraryID) != nil else {
            return false
        }
        try saveGrants(grants)
        return true
    }

    /// Resets the persisted MCP grant file to an empty fail-closed state (all libraries Off).
    /// Useful for explicit user recovery if `access.json` was corrupted externally.
    public func resetAllGrants() throws {
        try saveGrants([:])
    }

    /// App-facing diagnostic snapshot for rendering per-library sharing controls in SwiftUI.
    /// Pass `registered` when the caller knows what a valid `state.json` holds right now, to skip parsing it.
    /// Authorization never takes that shortcut.
    public func diagnostics(
        for libraries: [LibraryRecord], registered: [LibraryRecord]? = nil
    ) -> MCPAccessDiagnostics {
        let grants: [UUID: PersistedMCPAccessGrant]
        do {
            grants = try loadGrants()
        } catch let error as MCPAccessError {
            let offStatuses = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, MCPGrantStatus.off) })
            return MCPAccessDiagnostics(statusByLibraryID: offStatuses, error: error)
        } catch {
            let offStatuses = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, MCPGrantStatus.off) })
            return MCPAccessDiagnostics(statusByLibraryID: offStatuses, error: .invalidGrantState)
        }

        let persistedByID: [UUID: LibraryRecord]
        do {
            let persisted = try registered ?? loadRegisteredLibraries()
            persistedByID = Dictionary(uniqueKeysWithValues: persisted.map { ($0.id, $0) })
        } catch let error as MCPAccessError {
            let offStatuses = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, MCPGrantStatus.off) })
            return MCPAccessDiagnostics(statusByLibraryID: offStatuses, error: error)
        } catch {
            let offStatuses = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, MCPGrantStatus.off) })
            return MCPAccessDiagnostics(statusByLibraryID: offStatuses, error: .invalidState)
        }

        var result: [UUID: MCPGrantStatus] = [:]
        result.reserveCapacity(libraries.count)
        for library in libraries {
            guard let grant = grants[library.id], grant.level.allowsRead else {
                result[library.id] = .off
                continue
            }

            guard let persistedLibrary = persistedByID[library.id] else {
                result[library.id] = .invalidatedRootMismatch(configuredLevel: grant.level)
                continue
            }

            if verifyBoundRoot(for: persistedLibrary, against: grant) != nil {
                result[library.id] = .active(grant.level)
            } else if verifyLiveDirectoryRoot(for: persistedLibrary.rootPath) == nil {
                // Distinguish a missing/unreadable folder from a live swapped directory.
                if let normalized = Self.normalizedAbsolutePath(persistedLibrary.rootPath),
                   Self.isLeafSymbolicLink(atPath: normalized) {
                    result[library.id] = .invalidatedRootMismatch(configuredLevel: grant.level)
                } else {
                    result[library.id] = .inactiveRootUnavailable(configuredLevel: grant.level)
                }
            } else {
                result[library.id] = .invalidatedRootMismatch(configuredLevel: grant.level)
            }
        }

        let automatic = Set(result.keys.filter {
            result[$0]?.effectiveLevel == .readWrite && grants[$0]?.automaticReview == true
        })
        var diagnostics = MCPAccessDiagnostics(statusByLibraryID: result, error: nil, automaticReviewLibraryIDs: automatic)
        diagnostics.sharingIDs = grants.mapValues(Self.sharingID)
        return diagnostics
    }

    // MARK: - Strict State & Grant Loading

    /// Whether an authorized library is still registered to the same folder. A clean replacement
    /// keeps the ID, so the ID alone can't tell the old folder from the new one.
    func isRegistered(_ authorized: LibraryRecord) throws -> Bool {
        guard let identity = authorized.rootIdentity,
              let current = try loadRegisteredLibraries().first(where: { $0.id == authorized.id }),
              let registered = current.rootIdentity ?? verifyLiveDirectoryRoot(for: current.rootPath)?.rootIdentity
        else { return false }
        return registered.matches(identity)
    }

    private func loadRegisteredLibraries() throws -> [LibraryRecord] {
        guard try Self.regularFileExistsOrThrow(at: stateURL, invalidError: .invalidState) else {
            return []
        }

        let data: Data
        do {
            data = try Data(contentsOf: stateURL)
        } catch {
            throw MCPAccessError.invalidState
        }

        do {
            return try JSONDecoder().decode(ValidatedState.self, from: data).snapshot.libraries
        } catch {
            throw MCPAccessError.invalidState
        }
    }

    private func loadGrants(failIOAsPersistenceError: Bool = false) throws -> [UUID: PersistedMCPAccessGrant] {
        guard try Self.regularFileExistsOrThrow(
            at: accessFileURL,
            invalidError: .invalidGrantState,
            ioError: failIOAsPersistenceError ? .persistenceFailed : .invalidGrantState
        ) else {
            return [:]
        }

        let data: Data
        do {
            data = try Data(contentsOf: accessFileURL)
        } catch {
            throw failIOAsPersistenceError ? MCPAccessError.persistenceFailed : MCPAccessError.invalidGrantState
        }

        guard let rawObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawVersion = rawObject["schemaVersion"] as? NSNumber,
              CFGetTypeID(rawVersion) != CFBooleanGetTypeID(),
              rawVersion.intValue >= 1,
              rawVersion.intValue <= PersistedMCPAccessFile.currentSchemaVersion,
              rawObject["grants"] is [String: Any] else {
            throw MCPAccessError.invalidGrantState
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded: PersistedMCPAccessFile
        do {
            decoded = try decoder.decode(PersistedMCPAccessFile.self, from: data)
        } catch {
            throw MCPAccessError.invalidGrantState
        }

        guard decoded.schemaVersion >= 1,
              decoded.schemaVersion <= PersistedMCPAccessFile.currentSchemaVersion else {
            throw MCPAccessError.invalidGrantState
        }

        var result: [UUID: PersistedMCPAccessGrant] = [:]
        result.reserveCapacity(decoded.grants.count)
        for (rawKey, grant) in decoded.grants {
            guard let keyUUID = UUID(uuidString: rawKey),
                  keyUUID == grant.libraryID else {
                throw MCPAccessError.invalidGrantState
            }
            guard let normalizedBoundRoot = Self.normalizedAbsolutePath(grant.boundRootPath),
                  let normalizedBoundCanonical = Self.normalizedAbsolutePath(grant.boundCanonicalRootPath),
                  normalizedBoundRoot == grant.boundRootPath,
                  normalizedBoundCanonical == grant.boundCanonicalRootPath else {
                throw MCPAccessError.invalidGrantState
            }
            guard grant.level.allowsRead else {
                continue
            }
            result[keyUUID] = grant
        }

        return result
    }

    private func saveGrants(_ grants: [UUID: PersistedMCPAccessGrant]) throws {
        var activeGrants: [String: PersistedMCPAccessGrant] = [:]
        activeGrants.reserveCapacity(grants.count)
        for (id, grant) in grants where grant.level.allowsRead {
            activeGrants[id.uuidString] = grant
        }

        let payload = PersistedMCPAccessFile(
            schemaVersion: PersistedMCPAccessFile.currentSchemaVersion,
            grants: activeGrants
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601

        let data: Data
        do {
            data = try encoder.encode(payload)
        } catch {
            throw MCPAccessError.persistenceFailed
        }

        let directoryURL = accessFileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw MCPAccessError.persistenceFailed
        }

        guard Self.nonSymlinkDirectoryIdentity(atPath: directoryURL.path) != nil else {
            throw MCPAccessError.persistenceFailed
        }

        let tempURL = directoryURL.appendingPathComponent(
            ".access.json.\(UUID().uuidString).tmp",
            isDirectory: false
        )

        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw MCPAccessError.persistenceFailed
        }

        var writeSucceeded = false
        defer {
            close(fd)
            if !writeSucceeded {
                _ = unlink(tempURL.path)
            }
        }

        guard AppStateFileStorage.writeAllBytes(data, to: fd) == nil, fsync(fd) == 0 else {
            throw MCPAccessError.persistenceFailed
        }

        guard rename(tempURL.path, accessFileURL.path) == 0 else {
            throw MCPAccessError.persistenceFailed
        }

        writeSucceeded = true
    }

    // MARK: - Root Binding & Identity Verification

    private func verifyBoundRoot(
        for library: LibraryRecord,
        against grant: PersistedMCPAccessGrant
    ) -> VerifiedDirectoryRoot? {
        guard let liveRoot = verifyLiveDirectoryRoot(for: library.rootPath) else {
            return nil
        }

        guard liveRoot.normalizedRootPath == grant.boundRootPath,
              liveRoot.canonicalRootPath == grant.boundCanonicalRootPath,
              liveRoot.identity.systemNumber == grant.boundSystemNumber,
              liveRoot.identity.fileNumber == grant.boundFileNumber,
              PinnedRootIdentityGuard.matchesBoundRootIdentity(
                  library.rootIdentity,
                  liveRootIdentity: liveRoot.rootIdentity
              ) else {
            return nil
        }

        return liveRoot
    }

    /// Validates that `rawRootPath` is an absolute path pointing directly to a readable non-symlink
    /// directory and returns both its normalized and canonical paths along with its pinned
    /// filesystem and `LibraryRootIdentity`.
    private func verifyLiveDirectoryRoot(for rawRootPath: String) -> VerifiedDirectoryRoot? {
        guard let normalizedRootPath = Self.normalizedAbsolutePath(rawRootPath) else {
            return nil
        }

        // Leaf of the configured root path must be a real directory, never a symlink.
        guard let leafIdentity = Self.nonSymlinkDirectoryIdentity(atPath: normalizedRootPath) else {
            return nil
        }

        let canonicalURL = LibraryFileSystem.canonicalDirectoryURL(
            for: URL(fileURLWithPath: normalizedRootPath, isDirectory: true)
        )
        let canonicalRootPath = canonicalURL.path

        guard let canonicalIdentity = Self.nonSymlinkDirectoryIdentity(atPath: canonicalRootPath),
              canonicalIdentity == leafIdentity,
              FileManager.default.isReadableFile(atPath: canonicalRootPath) else {
            return nil
        }

        let dirFD = Darwin.open(canonicalRootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            return nil
        }
        defer { _ = Darwin.close(dirFD) }

        guard let rootIdentity = PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: dirFD),
              rootIdentity.filesystemIdentity == canonicalIdentity else {
            return nil
        }

        return VerifiedDirectoryRoot(
            normalizedRootPath: normalizedRootPath,
            canonicalRootPath: canonicalRootPath,
            identity: canonicalIdentity,
            rootIdentity: rootIdentity
        )
    }

    private static func sanitizedLibraryRecord(
        from persisted: LibraryRecord,
        root: VerifiedDirectoryRoot,
        includeVerifiedIdentity: Bool
    ) -> LibraryRecord {
        LibraryRecord(
            id: persisted.id,
            displayName: persisted.displayName,
            rootPath: root.canonicalRootPath,
            bookmarkData: nil,
            exclusions: LibraryFileSystem.normalizedExclusions(persisted.exclusions),
            lastDocumentPath: nil,
            readingPositions: [:],
            rootIdentity: includeVerifiedIdentity ? root.rootIdentity : nil
        )
    }

    private static func persistedRegistrationMatches(
        _ persisted: LibraryRecord,
        expected: LibraryRecord
    ) -> Bool {
        guard persisted.id == expected.id,
              persisted.displayName == expected.displayName,
              let persistedRoot = normalizedAbsolutePath(persisted.rootPath),
              let expectedRoot = normalizedAbsolutePath(expected.rootPath),
              persistedRoot == expectedRoot else {
            return false
        }
        return LibraryFileSystem.normalizedExclusions(persisted.exclusions)
            == LibraryFileSystem.normalizedExclusions(expected.exclusions)
    }

    private static func normalizedAbsolutePath(_ rawPath: String) -> String? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/") else {
            return nil
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true).standardizedFileURL.path
    }

    /// Returns `true` if `url` is an existing regular non-symlink file, `false` if absent (`ENOENT`),
    /// throws `ioError` on non-`ENOENT` `lstat` failures, and throws `invalidError` if it is a
    /// symlink, directory, or special file.
    private static func regularFileExistsOrThrow(
        at url: URL,
        invalidError: MCPAccessError,
        ioError: MCPAccessError? = nil
    ) throws -> Bool {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT {
                return false
            }
            throw ioError ?? invalidError
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw invalidError
        }
        return true
    }

    private static func isLeafSymbolicLink(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return false
        }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func nonSymlinkDirectoryIdentity(atPath path: String) -> FilesystemIdentity? {
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
    }
}
