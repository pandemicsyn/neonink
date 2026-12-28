import Foundation
@testable import NeonInkCore
import XCTest

final class MCPAccessStoreTests: XCTestCase {
    // MARK: - 1. Defaults & Wire Contract

    func testSharingIdentityChangesOnlyWhenSharingEnds() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let store = MCPAccessStore(stateURL: stateURL)
        let root = workspace.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: LibraryFileSystem.canonicalDirectoryURL(for: root).path)
        try saveLibraries([library], to: stateURL)
        try store.setAccessLevel(.readOnly, for: library.id)
        let original = try XCTUnwrap(store.sharingID(for: library.id))
        try store.setAccessLevel(.readWrite, for: library.id)
        XCTAssertEqual(try store.sharingID(for: library.id), original)
        try store.setAccessLevel(.off, for: library.id)
        XCTAssertNil(try store.sharingID(for: library.id))
        try store.setAccessLevel(.readOnly, for: library.id)
        let renewed = try XCTUnwrap(store.sharingID(for: library.id))
        XCTAssertNotEqual(renewed, original)
        try store.resetAllGrants()
        XCTAssertNil(try store.sharingID(for: library.id))
    }

    func testNoGrantsByDefaultAndAbsentStateFiles() throws {
        let workspace = try makeTempDirectory(prefix: "MCPDefaults")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = MCPAccessStore(stateURL: stateURL)

        // Neither state.json nor access.json exists yet.
        XCTAssertTrue(try store.sharedLibraries().isEmpty)
        XCTAssertTrue(try store.sharedLibraryGrants().isEmpty)
        XCTAssertEqual(try store.accessLevel(for: UUID()), .off)
        XCTAssertThrowsError(try store.authorize(libraryID: UUID(), write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertThrowsError(try store.authorize(libraryID: UUID(), write: true)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        // Register a library in state.json without creating any grants -> still Off by default.
        let libRoot = workspace.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        let library = LibraryRecord(
            displayName: "Personal Notes",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: libRoot).path
        )
        try saveLibraries([library], to: stateURL)

        XCTAssertTrue(try store.sharedLibraries().isEmpty)
        XCTAssertEqual(try store.accessLevel(for: library.id), .off)
        XCTAssertThrowsError(try store.authorize(libraryID: library.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        // Verify MCPAccessLevel contract and wire naming.
        XCTAssertEqual(MCPAccessLevel.off.rawValue, "off")
        XCTAssertEqual(MCPAccessLevel.readOnly.rawValue, "readOnly")
        XCTAssertEqual(MCPAccessLevel.readWrite.rawValue, "readWrite")
        XCTAssertEqual(MCPAccessLevel.off.wireValue, "off")
        XCTAssertEqual(MCPAccessLevel.readOnly.wireValue, "read_only")
        XCTAssertEqual(MCPAccessLevel.readWrite.wireValue, "read_write")
        XCTAssertFalse(MCPAccessLevel.off.allowsRead)
        XCTAssertFalse(MCPAccessLevel.off.allowsWrite)
        XCTAssertTrue(MCPAccessLevel.readOnly.allowsRead)
        XCTAssertFalse(MCPAccessLevel.readOnly.allowsWrite)
        XCTAssertTrue(MCPAccessLevel.readWrite.allowsRead)
        XCTAssertTrue(MCPAccessLevel.readWrite.allowsWrite)
    }

    // MARK: - 2. Explicit Levels, Sanitization, Persistence & Immediate Revocation

    func testExplicitAccessLevelsSanitizationAndRecheckAfterRevocation() throws {
        let workspace = try makeTempDirectory(prefix: "MCPGrantLifecycle")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let privateRoot = workspace.appendingPathComponent("PrivateDiary", isDirectory: true)
        let docsRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
        let projectRoot = workspace.appendingPathComponent("Project", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)

        for root in [privateRoot, docsRoot, projectRoot] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            _ = try writeUTF8("# Sample\n\nBody.\n", to: "index.md", in: root)
        }

        let beforePrivate = try snapshotDirectoryInventory(at: privateRoot)
        let beforeDocs = try snapshotDirectoryInventory(at: docsRoot)
        let beforeProject = try snapshotDirectoryInventory(at: projectRoot)

        let privateLib = LibraryRecord(
            displayName: "Private Diary",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: privateRoot).path,
            bookmarkData: Data("private-bookmark".utf8),
            lastDocumentPath: "secret.md"
        )
        var docsLib = LibraryRecord(
            displayName: "Team Docs",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: docsRoot).path,
            bookmarkData: Data("docs-bookmark".utf8),
            exclusions: ["./drafts/", "build", "drafts"],
            lastDocumentPath: "index.md"
        )
        var projectLib = LibraryRecord(
            displayName: "Migration Project",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: projectRoot).path,
            bookmarkData: Data("project-bookmark".utf8),
            exclusions: ["vendor"],
            lastDocumentPath: "plan.md"
        )

        docsLib.documentFolds = sampleDocumentFolds(path: "index.md")
        projectLib.documentFolds = sampleDocumentFolds(path: "plan.md")
        try saveLibraries([privateLib, docsLib, projectLib], to: stateURL)
        XCTAssertEqual(
            PersistenceStore(fileURL: stateURL).load().libraries.map(\.documentFolds),
            [nil, docsLib.documentFolds, projectLib.documentFolds]
        )
        // Grant checks must succeed without consulting any private reading history.
        let positions = PersistenceStore(fileURL: stateURL).positionsDatabaseURL
        let inaccessible = Data("not a position database".utf8)
        try inaccessible.write(to: positions)

        let appWriter = MCPAccessStore(stateURL: stateURL)
        let serverReader = MCPAccessStore(stateURL: stateURL)

        try appWriter.setAccessLevel(.readOnly, for: docsLib.id)
        try appWriter.setAccessLevel(.readWrite, for: projectLib.id)

        // Verify access.json is co-located outside user libraries with owner-only permissions.
        XCTAssertTrue(FileManager.default.fileExists(atPath: appWriter.accessFileURL.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: appWriter.accessFileURL.path)
        let posixPerms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(posixPerms, 0o600)

        // Server sees only shared libraries in deterministic state.json order.
        let shared = try serverReader.sharedLibraries()
        XCTAssertEqual(shared.map(\.id), [docsLib.id, projectLib.id])
        XCTAssertEqual(shared.compactMap(\.documentFolds), [])
        let grants = try serverReader.sharedLibraryGrants()
        XCTAssertEqual(grants.map(\.accessLevel), [.readOnly, .readWrite])

        // Verify app-only state is completely stripped on every returned LibraryRecord.
        let authorizedDocs = try serverReader.authorize(libraryID: docsLib.id, write: false)
        XCTAssertEqual(authorizedDocs.id, docsLib.id)
        XCTAssertEqual(authorizedDocs.displayName, "Team Docs")
        XCTAssertEqual(authorizedDocs.rootPath, docsLib.rootPath)
        XCTAssertEqual(authorizedDocs.exclusions, ["drafts", "build"])
        XCTAssertNil(authorizedDocs.bookmarkData)
        XCTAssertNil(authorizedDocs.lastDocumentPath)
        XCTAssertNil(authorizedDocs.documentFolds)

        // Read-only library denies write with .writeAccessRequired.
        XCTAssertThrowsError(try serverReader.authorize(libraryID: docsLib.id, write: true)) { error in
            XCTAssertEqual(error as? MCPAccessError, .writeAccessRequired)
        }

        // Read-write library allows both read and write, with app-only state stripped.
        let authorizedProject = try serverReader.authorize(libraryID: projectLib.id, write: true)
        XCTAssertEqual(authorizedProject.id, projectLib.id)
        XCTAssertNil(authorizedProject.bookmarkData)
        XCTAssertNil(authorizedProject.lastDocumentPath)
        XCTAssertNil(authorizedProject.documentFolds)
        XCTAssertEqual(try Data(contentsOf: positions), inaccessible)

        // Private and unknown UUIDs return the exact same .accessDenied error for both read & write.
        let unknownID = UUID()
        for targetID in [privateLib.id, unknownID] {
            for needsWrite in [false, true] {
                XCTAssertThrowsError(try serverReader.authorize(libraryID: targetID, write: needsWrite)) { error in
                    XCTAssertEqual(error as? MCPAccessError, .accessDenied)
                }
            }
        }

        // Downgrading readWrite -> readOnly takes effect immediately on the next server call.
        try appWriter.setAccessLevel(.readOnly, for: projectLib.id)
        XCTAssertEqual(try serverReader.accessLevel(for: projectLib.id), .readOnly)
        XCTAssertNoThrow(try serverReader.authorize(libraryID: projectLib.id, write: false))
        XCTAssertThrowsError(try serverReader.authorize(libraryID: projectLib.id, write: true)) { error in
            XCTAssertEqual(error as? MCPAccessError, .writeAccessRequired)
        }

        // Revoking via .off and via revokeAccess takes effect immediately on the next server call.
        try appWriter.setAccessLevel(.off, for: docsLib.id)
        XCTAssertEqual(try serverReader.sharedLibraries().map(\.id), [projectLib.id])
        XCTAssertThrowsError(try serverReader.authorize(libraryID: docsLib.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        try appWriter.revokeAccess(for: projectLib.id)
        XCTAssertTrue(try serverReader.sharedLibraries().isEmpty)
        XCTAssertThrowsError(try serverReader.authorize(libraryID: projectLib.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        // Verify zero files were written inside any user library directory.
        XCTAssertEqual(try snapshotDirectoryInventory(at: privateRoot), beforePrivate)
        XCTAssertEqual(try snapshotDirectoryInventory(at: docsRoot), beforeDocs)
        XCTAssertEqual(try snapshotDirectoryInventory(at: projectRoot), beforeProject)
    }

    // MARK: - 3. No Private Root Metadata or Path Leakage

    func testAccessFileNeverLeaksPrivateRootMetadata() throws {
        let workspace = try makeTempDirectory(prefix: "MCPPrivacy")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let privateRoot = workspace.appendingPathComponent("UltraPrivateTaxVault", isDirectory: true)
        let sharedRoot = workspace.appendingPathComponent("SharedDocs", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: privateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sharedRoot, withIntermediateDirectories: true)

        let privateLib = LibraryRecord(
            displayName: "Tax Returns 2026",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: privateRoot).path
        )
        let sharedLib = LibraryRecord(
            displayName: "Shared Docs",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: sharedRoot).path
        )
        try saveLibraries([privateLib, sharedLib], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readOnly, for: sharedLib.id)

        // Granting then revoking removes all traces of the revoked library from access.json.
        try store.setAccessLevel(.readWrite, for: privateLib.id)
        try store.setAccessLevel(.off, for: privateLib.id)
        let rawAccessJSON = try String(contentsOf: store.accessFileURL, encoding: .utf8)
        XCTAssertFalse(rawAccessJSON.contains("UltraPrivateTaxVault"))
        XCTAssertFalse(rawAccessJSON.contains(privateLib.id.uuidString))
        XCTAssertTrue(rawAccessJSON.contains(sharedLib.id.uuidString))
    }

    // MARK: - 4. Exclusions & Display Name Updates Reflected Immediately

    func testExclusionsAndDisplayNameChangesApplyImmediatelyWithoutRegrant() throws {
        let workspace = try makeTempDirectory(prefix: "MCPExclusions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Repo", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var lib = LibraryRecord(
            displayName: "Original Repo",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: root).path,
            exclusions: ["build", "dist"]
        )
        try saveLibraries([lib], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readWrite, for: lib.id)

        let before = try store.authorize(libraryID: lib.id, write: true)
        XCTAssertEqual(before.displayName, "Original Repo")
        XCTAssertEqual(before.exclusions, ["build", "dist"])

        // Persist updated exclusions & displayName in state.json without touching access.json.
        lib.displayName = "Renamed Repo"
        lib.exclusions = ["./private-notes/", "generated/*.html", "private-notes", ""]
        try saveLibraries([lib], to: stateURL)

        let afterAuth = try store.authorize(libraryID: lib.id, write: true)
        XCTAssertEqual(afterAuth.displayName, "Renamed Repo")
        XCTAssertEqual(afterAuth.exclusions, ["private-notes", "generated/*.html"])

        let afterShared = try store.sharedLibraries()
        XCTAssertEqual(afterShared.count, 1)
        XCTAssertEqual(afterShared[0].exclusions, ["private-notes", "generated/*.html"])
        XCTAssertEqual(afterShared[0].displayName, "Renamed Repo")
    }

    // MARK: - 5. Fail Closed on Invalid State File

    private func grantDocsReadWrite(
        in workspace: URL
    ) throws -> (library: LibraryRecord, stateURL: URL, store: MCPAccessStore) {
        let root = workspace.appendingPathComponent("Docs", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let lib = LibraryRecord(
            displayName: "Docs",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: root).path
        )
        try saveLibraries([lib], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readWrite, for: lib.id)
        return (lib, stateURL, store)
    }

    func testFailClosedOnInvalidStateFile() throws {
        let workspace = try makeTempDirectory(prefix: "MCPInvalidState")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let (lib, stateURL, store) = try grantDocsReadWrite(in: workspace)
        XCTAssertEqual(try store.sharedLibraries().count, 1)

        // Case A: Corrupted JSON in state.json
        try Data("{corrupt json".utf8).write(to: stateURL, options: .atomic)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }
        XCTAssertThrowsError(try store.authorize(libraryID: lib.id, write: false)) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }
        XCTAssertThrowsError(try store.setAccessLevel(.readOnly, for: lib.id)) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        // Case B: Empty JSON object missing "libraries" key
        try Data("{\"unrelated\": true}".utf8).write(to: stateURL, options: .atomic)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        // An empty list is valid, but a current state file without the list is not.
        try saveLibraries([], to: stateURL)
        XCTAssertEqual(try store.sharedLibraries(), [])
        var withoutLibraries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
        XCTAssertNotNil(withoutLibraries.removeValue(forKey: "libraries"))
        try JSONSerialization.data(withJSONObject: withoutLibraries).write(to: stateURL, options: .atomic)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        // Case C: Unsupported schemaVersion (future version 99 and version 0)
        for badVersion in [0, 1, 2, 99] {
            let badPayload = "{\"schemaVersion\": \(badVersion), \"libraries\": []}"
            try Data(badPayload.utf8).write(to: stateURL, options: .atomic)
            XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }
        }

        // Case D: Duplicate library IDs in state.json
        try saveLibraries([lib, lib], to: stateURL)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }
        XCTAssertThrowsError(try store.authorize(libraryID: lib.id, write: false)) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        // A valid library list never vouches for a damaged file.
        try saveLibraries([lib], to: stateURL)
        XCTAssertNoThrow(try store.authorize(libraryID: lib.id, write: false))
        var damaged = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
        damaged["pendingLibraryRemovals"] = "damaged"
        try JSONSerialization.data(withJSONObject: damaged).write(to: stateURL, options: .atomic)
        XCTAssertThrowsError(try store.authorize(libraryID: lib.id, write: false)) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        // Case E: Symlinked state.json
        let realState = workspace.appendingPathComponent("AppSupport/real-state.json", isDirectory: false)
        try saveLibraries([lib], to: realState)
        try FileManager.default.removeItem(at: stateURL)
        try FileManager.default.createSymbolicLink(at: stateURL, withDestinationURL: realState)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }
    }

    // MARK: - 6. Fail Closed on Invalid Grant File & Recovery

    func testFailClosedOnInvalidGrantFileAndResetRecovery() throws {
        let workspace = try makeTempDirectory(prefix: "MCPInvalidGrants")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let (lib, _, store) = try grantDocsReadWrite(in: workspace)

        // Case A: Corrupted JSON in access.json
        try Data("not-json".utf8).write(to: store.accessFileURL, options: .atomic)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }
        XCTAssertThrowsError(try store.authorize(libraryID: lib.id, write: false)) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }
        XCTAssertThrowsError(try store.revokeAccess(for: lib.id)) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }

        // Case B: Unsupported schemaVersion
        try Data("{\"schemaVersion\": 2, \"grants\": {}}".utf8).write(to: store.accessFileURL, options: .atomic)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }

        // Literal JSON keeps the wire format independent of the production encoder.
        func writeGrant(key: UUID, level: String, path: String) throws {
            let json = """
            {
              "schemaVersion": 1,
              "grants": {
                "\(key.uuidString)": {
                  "libraryID": "\(lib.id.uuidString)",
                  "level": "\(level)",
                  "boundRootPath": "\(path)",
                  "boundCanonicalRootPath": "\(lib.rootPath)",
                  "boundSystemNumber": 1,
                  "boundFileNumber": 2,
                  "updatedAt": "2026-01-01T00:00:00Z"
                }
              }
            }
            """
            try Data(json.utf8).write(to: store.accessFileURL, options: .atomic)
        }

        // Control: the template decodes, so each case below fails only for its changed field.
        try writeGrant(key: lib.id, level: "readOnly", path: lib.rootPath)
        XCTAssertNoThrow(try store.sharedLibraries())

        // Case C: Invalid access level value
        try writeGrant(key: lib.id, level: "admin", path: lib.rootPath)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }

        // Case D: Dictionary key UUID does not match grant.libraryID
        try writeGrant(key: UUID(), level: "readOnly", path: lib.rootPath)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }

        // Case E: Relative boundRootPath
        try writeGrant(key: lib.id, level: "readOnly", path: "relative/docs")
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }

        // Case F: Symlinked access.json
        let realGrants = workspace.appendingPathComponent("AppSupport/MCP/real-access.json", isDirectory: false)
        try Data("{\"schemaVersion\": 1, \"grants\": {}}".utf8).write(to: realGrants, options: .atomic)
        try FileManager.default.removeItem(at: store.accessFileURL)
        try FileManager.default.createSymbolicLink(at: store.accessFileURL, withDestinationURL: realGrants)
        XCTAssertThrowsError(try store.sharedLibraries()) { XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState) }

        // Diagnostics surfaces the error while failing closed to .off for all libraries.
        let diag = store.diagnostics(for: [lib])
        XCTAssertEqual(diag.error, .invalidGrantState)
        XCTAssertEqual(diag.statusByLibraryID[lib.id], .off)

        // Explicit resetAllGrants replaces the broken/symlinked file with a clean empty grant store.
        try store.resetAllGrants()
        XCTAssertTrue(try store.sharedLibraries().isEmpty)
        XCTAssertNil(store.diagnostics(for: [lib]).error)
    }

    // MARK: - 7. Fail Closed on Root Swaps, Symlink Swaps & Missing/Unregistered Libraries

    func testFailClosedOnRootSwapsSymlinksAndStateDivergence() throws {
        let workspace = try makeTempDirectory(prefix: "MCPRootSwaps")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let secretRoot = workspace.appendingPathComponent("Secret", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)

        for dir in [rootA, rootB, secretRoot] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let canonicalA = LibraryFileSystem.canonicalDirectoryURL(for: rootA)
        let canonicalB = LibraryFileSystem.canonicalDirectoryURL(for: rootB)
        let canonicalSecret = LibraryFileSystem.canonicalDirectoryURL(for: secretRoot)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: canonicalA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: canonicalB.path)
        try saveLibraries([libA, libB], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readWrite, for: libA.id)
        try store.setAccessLevel(.readOnly, for: libB.id)

        // Subcase 1: In-place directory replacement (same path, new inode).
        let backupA = workspace.appendingPathComponent("LibA_backup", isDirectory: true)
        try FileManager.default.moveItem(at: canonicalA, to: backupA)
        try FileManager.default.createDirectory(at: canonicalA, withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: true)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        // Healthy library B continues to work while swapped library A fails closed.
        XCTAssertEqual(try store.sharedLibraries().map(\.id), [libB.id])
        XCTAssertEqual(
            store.diagnostics(for: [libA, libB]).statusByLibraryID[libA.id],
            .invalidatedRootMismatch(configuredLevel: .readWrite)
        )

        // Subcase 2: Replace LibA with symlink pointing to Secret.
        try FileManager.default.removeItem(at: canonicalA)
        try FileManager.default.createSymbolicLink(at: canonicalA, withDestinationURL: canonicalSecret)
        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [libA]).statusByLibraryID[libA.id],
            .invalidatedRootMismatch(configuredLevel: .readWrite)
        )

        // Subcase 3: Symlink pointing back to the original moved directory (same inode, leaf is symlink!).
        try FileManager.default.removeItem(at: canonicalA)
        try FileManager.default.createSymbolicLink(at: canonicalA, withDestinationURL: backupA)
        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [libA]).statusByLibraryID[libA.id],
            .invalidatedRootMismatch(configuredLevel: .readWrite)
        )

        // Subcase 4: Directory missing / offline.
        try FileManager.default.removeItem(at: canonicalA)
        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [libA]).statusByLibraryID[libA.id],
            .inactiveRootUnavailable(configuredLevel: .readWrite)
        )

        // Subcase 5: state.json rootPath changed to the moved original dir (same inode, different path) without re-granting.
        var movedLibA = libA
        movedLibA.rootPath = LibraryFileSystem.canonicalDirectoryURL(for: backupA).path
        try saveLibraries([movedLibA, libB], to: stateURL)
        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [movedLibA]).statusByLibraryID[libA.id],
            .invalidatedRootMismatch(configuredLevel: .readWrite)
        )

        // Subcase 6: Restore original directory at original path -> matches bound path & inode again,
        // then remove libA from state.json while grant still lingers in access.json -> fails closed!
        try FileManager.default.moveItem(at: backupA, to: canonicalA)
        try saveLibraries([libA, libB], to: stateURL)
        XCTAssertNoThrow(try store.authorize(libraryID: libA.id, write: true))

        try saveLibraries([libB], to: stateURL)
        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(try store.sharedLibraries().map(\.id), [libB.id])
        // Revoking an already-removed library still succeeds cleanly.
        XCTAssertNoThrow(try store.revokeAccess(for: libA.id))
    }

    func testFailClosedOnAncestorSymlinkSwapAndRejectsGrantToSymlinkRoot() throws {
        let workspace = try makeTempDirectory(prefix: "MCPAncestorSymlink")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let parent1 = workspace.appendingPathComponent("Parent1", isDirectory: true)
        let parent2 = workspace.appendingPathComponent("Parent2", isDirectory: true)
        let child1 = parent1.appendingPathComponent("Shared", isDirectory: true)
        let child2 = parent2.appendingPathComponent("Shared", isDirectory: true)
        try FileManager.default.createDirectory(at: child1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: child2, withIntermediateDirectories: true)

        let parentLink = workspace.appendingPathComponent("ParentLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: parent1)

        let leafLink = workspace.appendingPathComponent("LeafLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: leafLink, withDestinationURL: child1)

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let viaAncestorLinkLib = LibraryRecord(
            displayName: "ViaAncestorLink",
            rootPath: parentLink.appendingPathComponent("Shared", isDirectory: true).path
        )
        let leafLinkLib = LibraryRecord(
            displayName: "LeafLink",
            rootPath: leafLink.path
        )
        try saveLibraries([viaAncestorLinkLib, leafLinkLib], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)

        // Leaf symlink root cannot be granted at all.
        XCTAssertThrowsError(try store.setAccessLevel(.readOnly, for: leafLinkLib.id)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }

        // Ancestor symlink root binds to parent1/Shared; repointing parentLink -> parent2 fails closed.
        try store.setAccessLevel(.readOnly, for: viaAncestorLinkLib.id)
        XCTAssertNoThrow(try store.authorize(libraryID: viaAncestorLinkLib.id, write: false))

        try FileManager.default.removeItem(at: parentLink)
        try FileManager.default.createSymbolicLink(at: parentLink, withDestinationURL: parent2)

        XCTAssertThrowsError(try store.authorize(libraryID: viaAncestorLinkLib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertTrue(try store.sharedLibraries().isEmpty)
    }

    // MARK: - 8. Registration Matching & Revocation Failure Distinctions

    func testSetAccessLevelMatchingRejectsStalePersistedRegistration() throws {
        let workspace = try makeTempDirectory(prefix: "MCPMatchingRegistration")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let canonicalA = LibraryFileSystem.canonicalDirectoryURL(for: rootA)
        let canonicalB = LibraryFileSystem.canonicalDirectoryURL(for: rootB)
        let persisted = LibraryRecord(
            displayName: "Original",
            rootPath: canonicalA.path,
            exclusions: ["build"]
        )
        try saveLibraries([persisted], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)

        // Stale exclusions mismatch -> fail closed without writing grant.
        var differentExclusions = persisted
        differentExclusions.exclusions = ["build", "secrets"]
        XCTAssertThrowsError(
            try store.setAccessLevel(.readWrite, for: persisted.id, matching: differentExclusions)
        ) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        // Stale rootPath mismatch -> fail closed without writing grant.
        var differentRoot = persisted
        differentRoot.rootPath = canonicalB.path
        XCTAssertThrowsError(
            try store.setAccessLevel(.readOnly, for: persisted.id, matching: differentRoot)
        ) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        // Stale displayName mismatch -> fail closed without writing grant.
        var differentName = persisted
        differentName.displayName = "Renamed"
        XCTAssertThrowsError(
            try store.setAccessLevel(.readOnly, for: persisted.id, matching: differentName)
        ) { XCTAssertEqual($0 as? MCPAccessError, .invalidState) }

        XCTAssertTrue(try store.sharedLibraries().isEmpty)

        // Equivalent normalized exclusions and matching root/name succeed.
        var equivalent = persisted
        equivalent.exclusions = ["./build/", "build"]
        XCTAssertNoThrow(try store.setAccessLevel(.readOnly, for: persisted.id, matching: equivalent))
        XCTAssertEqual(try store.accessLevel(for: persisted.id), .readOnly)
    }

    func testRevokeAccessDistinguishesPersistenceFailureFromCorruptGrantStore() throws {
        try XCTSkipIf(geteuid() == 0, "POSIX permission failure simulation requires non-root user.")

        let workspace = try makeTempDirectory(prefix: "MCPRevokeFailure")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("SharedA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("PrivateB", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let libA = LibraryRecord(
            displayName: "SharedA",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: rootA).path
        )
        let libB = LibraryRecord(
            displayName: "PrivateB",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: rootB).path
        )
        try saveLibraries([libA, libB], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readWrite, for: libA.id)

        let mcpDir = store.accessFileURL.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.accessFileURL.path)
        }

        // Read-only MCP directory: revoking unshared libB is a no-op; revoking shared libA throws .persistenceFailed.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: mcpDir.path)
        XCTAssertEqual(try store.revokeAccess(for: libB.id), false)
        XCTAssertThrowsError(try store.revokeAccess(for: libA.id)) {
            XCTAssertEqual($0 as? MCPAccessError, .persistenceFailed)
        }
        // Grant for libA is still live on disk.
        XCTAssertNoThrow(try store.authorize(libraryID: libA.id, write: true))

        // Unreadable access.json (0o000): authorize fails closed with .invalidGrantState,
        // while revokeAccess throws .persistenceFailed (permission error may hide a live grant).
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.accessFileURL.path)
        XCTAssertThrowsError(try store.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .invalidGrantState)
        }
        XCTAssertThrowsError(try store.revokeAccess(for: libA.id)) {
            XCTAssertEqual($0 as? MCPAccessError, .persistenceFailed)
        }

        // Explicit resetAllGrants atomically replaces the unreadable file.
        try store.resetAllGrants()
        XCTAssertTrue(try store.sharedLibraries().isEmpty)
    }
}
