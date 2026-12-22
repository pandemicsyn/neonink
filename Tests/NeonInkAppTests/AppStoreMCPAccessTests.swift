import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class AppStoreMCPAccessTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "AppStoreMCPAccessTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func directorySnapshot(at root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        )
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                result[relative] = try Data(contentsOf: url)
            }
        }
        return result
    }

    private func makeStore(appSupportDir: URL) throws -> (store: AppStore, persistence: PersistenceStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, persistence)
    }

    // MARK: - 1. Default Off, Explicit Grants, Persistence Across Relaunch

    func testNewLibrariesDefaultToOffAndPersistExplicitGrantsAcrossRelaunch() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreMCPPersist")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        _ = try writeUTF8("# Notes\n\nPrivate.\n", to: "notes.md", in: rootA)
        _ = try writeUTF8("# Plan\n\nShared.\n", to: "plan.md", in: rootB)

        let beforeA = try directorySnapshot(at: rootA)
        let beforeB = try directorySnapshot(at: rootB)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let libA = try XCTUnwrap(store.addLibrary(url: rootA))
        let libB = try XCTUnwrap(store.addLibrary(url: rootB))
        await store.lastMonitoringTask?.value

        // Both libraries default to Off.
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .off)
        XCTAssertEqual(store.mcpAccessLevel(for: libB.id), .off)
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertTrue(try serverView.sharedLibraries().isEmpty)

        // Grant explicit Read Only to A and Read & Write to B.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: libA.id))
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libB.id))

        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .readOnly)
        XCTAssertEqual(store.mcpAccessLevel(for: libB.id), .readWrite)
        XCTAssertEqual(try serverView.sharedLibraries().map(\.id), [libA.id, libB.id])
        XCTAssertNoThrow(try serverView.authorize(libraryID: libA.id, write: false))
        XCTAssertThrowsError(try serverView.authorize(libraryID: libA.id, write: true)) {
            XCTAssertEqual($0 as? MCPAccessError, .writeAccessRequired)
        }
        XCTAssertNoThrow(try serverView.authorize(libraryID: libB.id, write: true))

        // Relaunch a fresh AppStore against the same persistence directory.
        let (relaunched, _) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }

        XCTAssertEqual(relaunched.mcpAccessLevel(for: libA.id), .readOnly)
        XCTAssertEqual(relaunched.mcpAccessLevel(for: libB.id), .readWrite)
        XCTAssertEqual(relaunched.mcpGrantStatus(for: libA.id), .active(.readOnly))
        XCTAssertEqual(relaunched.mcpGrantStatus(for: libB.id), .active(.readWrite))

        // Revoke via AppStore -> server immediately denies on next call.
        XCTAssertTrue(relaunched.setMCPAccessLevel(.off, for: libB.id))
        XCTAssertEqual(relaunched.mcpAccessLevel(for: libB.id), .off)
        XCTAssertThrowsError(try serverView.authorize(libraryID: libB.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(try serverView.sharedLibraries().map(\.id), [libA.id])

        // User library folders remain strictly untouched.
        XCTAssertEqual(try directorySnapshot(at: rootA), beforeA)
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeB)
    }

    // MARK: - 2. Removal Revokes Grant Immediately

    func testRemoveLibraryRevokesMCPAccessAndPreservesOtherSharedLibraries() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreMCPRemove")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Beta", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        _ = try writeUTF8("# Alpha\n", to: "alpha.md", in: rootA)
        _ = try writeUTF8("# Beta\n", to: "beta.md", in: rootB)

        let beforeA = try directorySnapshot(at: rootA)
        let beforeB = try directorySnapshot(at: rootB)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let libA = try XCTUnwrap(store.addLibrary(url: rootA))
        let libB = try XCTUnwrap(store.addLibrary(url: rootB))
        await store.lastMonitoringTask?.value

        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libA.id))
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: libB.id))
        store.openSharingSettings(for: libA.id)
        XCTAssertEqual(store.sharingEditorLibrary?.id, libA.id)

        // Remove libA -> grant and sharing sheet must clear synchronously before async cleanup finishes.
        store.removeLibrary(id: libA.id)
        XCTAssertNil(store.sharingEditorLibrary)
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .off)

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertThrowsError(try serverView.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(try serverView.sharedLibraries().map(\.id), [libB.id])
        XCTAssertNoThrow(try serverView.authorize(libraryID: libB.id, write: false))

        let rawAccessJSON = try String(contentsOf: serverView.accessFileURL, encoding: .utf8)
        XCTAssertFalse(rawAccessJSON.contains(libA.id.uuidString))
        XCTAssertTrue(rawAccessJSON.contains(libB.id.uuidString))

        await store.lastRemoveLibraryTask?.value
        XCTAssertEqual(try directorySnapshot(at: rootA), beforeA)
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeB)
    }

    // MARK: - 3. Reconnect Revokes Grant (Moved Folder & Same Folder)

    func testReconnectLibraryRevokesMCPAccessForMovedAndSameFolder() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreMCPReconnect")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let originalRoot = workspace.appendingPathComponent("Original", isDirectory: true)
        let movedRoot = workspace.appendingPathComponent("Moved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: originalRoot, withIntermediateDirectories: true)
        _ = try writeUTF8("# Doc\n", to: "doc.md", in: originalRoot)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: originalRoot))
        await store.lastMonitoringTask?.value
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertNoThrow(try serverView.authorize(libraryID: lib.id, write: true))

        // Move folder on disk, then reconnect library to the moved folder -> grant must be revoked.
        try FileManager.default.moveItem(at: originalRoot, to: movedRoot)
        store.reconnectLibrary(id: lib.id, to: movedRoot)
        await store.lastMonitoringTask?.value

        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .off)
        XCTAssertTrue(store.statusBanner?.message.contains("Agent access was turned off") == true)
        XCTAssertThrowsError(try serverView.authorize(libraryID: lib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        XCTAssertTrue(try serverView.sharedLibraries().isEmpty)

        // Explicitly re-grant after reconnect -> server now authorizes the reconnected canonical root.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id))
        let authorized = try serverView.authorize(libraryID: lib.id, write: false)
        XCTAssertEqual(authorized.rootPath, LibraryFileSystem.canonicalDirectoryURL(for: movedRoot).path)

        // Reconnecting again even to the EXACT same folder still revokes MCP access.
        store.reconnectLibrary(id: lib.id, to: movedRoot)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)
        XCTAssertThrowsError(try serverView.authorize(libraryID: lib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
    }

    // MARK: - 4. Exclusions Updates Preserve Grant & Propagate Immediately

    func testUpdateLibraryExclusionsPreservesGrantAndPropagatesImmediately() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreMCPExclusions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Repo", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try writeUTF8("# Readme\n", to: "README.md", in: root)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: root))
        await store.lastMonitoringTask?.value
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))

        XCTAssertTrue(store.updateLibraryExclusions(id: lib.id, exclusions: ["private-drafts", "build"]))
        await store.lastMonitoringTask?.value

        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .readWrite)
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        let authorized = try serverView.authorize(libraryID: lib.id, write: true)
        XCTAssertEqual(authorized.exclusions, ["private-drafts", "build"])
    }

    // MARK: - 5. Root Swap & Corrupted Grant Recovery in AppStore

    func testRootSwapDiagnosticsAndCorruptedGrantRecovery() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreMCPRecovery")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Swappable", isDirectory: true)
        let backup = workspace.appendingPathComponent("SwappableBackup", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try writeUTF8("# Doc\n", to: "doc.md", in: root)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: root))
        await store.lastMonitoringTask?.value
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))

        // Swap the folder on disk in-place (same path, new inode).
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: root)
        try FileManager.default.moveItem(at: canonicalRoot, to: backup)
        try FileManager.default.createDirectory(at: canonicalRoot, withIntermediateDirectories: true)

        store.refreshMCPAccessState()
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .invalidatedRootMismatch(configuredLevel: .readWrite))

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertThrowsError(try serverView.authorize(libraryID: lib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }

        // User explicitly re-grants access to the new folder -> re-binds cleanly.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id))
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .active(.readOnly))
        XCTAssertNoThrow(try serverView.authorize(libraryID: lib.id, write: false))

        // Corrupt access.json externally -> AppStore surfaces error and fails closed.
        try Data("{corrupted".utf8).write(to: serverView.accessFileURL, options: .atomic)
        store.refreshMCPAccessState()
        XCTAssertNotNil(store.mcpAccessStoreErrorMessage)
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)

        // Reset restores clean fail-closed state.
        XCTAssertTrue(store.resetAllMCPAccessGrants())
        XCTAssertNil(store.mcpAccessStoreErrorMessage)
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)
        XCTAssertTrue(try serverView.sharedLibraries().isEmpty)
    }

    // MARK: - 6. Failure Paths: Reconnect Revocation Failure, State Save Failure, Remove Failure, Corrupt Store

    func testReconnectAbortsOnRevocationFailureKeepsTruthfulUIAndRecovers() async throws {
        try XCTSkipIf(geteuid() == 0, "POSIX permission failure simulation requires non-root user.")

        let workspace = try makeTempDirectory(prefix: "AppStoreMCPReconnectFail")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootA2 = workspace.appendingPathComponent("AlphaMoved", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Beta", isDirectory: true)
        let rootB2 = workspace.appendingPathComponent("BetaMoved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [rootA, rootA2, rootB, rootB2] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = try writeUTF8("# Doc\n", to: "doc.md", in: dir)
        }

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let libA = try XCTUnwrap(store.addLibrary(url: rootA))
        let libB = try XCTUnwrap(store.addLibrary(url: rootB))
        await store.lastMonitoringTask?.value

        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libA.id))
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        let mcpDir = serverView.accessFileURL.deletingLastPathComponent()

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
        }

        // Lock MCP directory so revoking libA's grant fails while access.json remains readable and live.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: mcpDir.path)

        let canonicalA = LibraryFileSystem.canonicalDirectoryURL(for: rootA).path
        // Reconnect to the SAME root must abort instead of leaving the root authorized while claiming Off.
        store.reconnectLibrary(id: libA.id, to: rootA)
        XCTAssertEqual(store.library(for: libA.id)?.rootPath, canonicalA)
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .readWrite)
        XCTAssertEqual(store.mcpGrantStatus(for: libA.id), .active(.readWrite))
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertFalse(store.statusBanner?.message.contains("Agent access was turned off") == true)
        XCTAssertNoThrow(try serverView.authorize(libraryID: libA.id, write: true))

        // Reconnect to a DIFFERENT root also aborts cleanly while revocation fails.
        store.reconnectLibrary(id: libA.id, to: rootA2)
        XCTAssertEqual(store.library(for: libA.id)?.rootPath, canonicalA)
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .readWrite)
        XCTAssertEqual(store.statusBanner?.kind, .warning)

        // Unshared libB remains usable and reconnects cleanly without writing to MCP/.
        store.reconnectLibrary(id: libB.id, to: rootB2)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(
            store.library(for: libB.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: rootB2).path
        )

        // Restore permissions -> recovery succeeds and reconnect revokes libA's grant cleanly.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
        store.reconnectLibrary(id: libA.id, to: rootA2)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(
            store.library(for: libA.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: rootA2).path
        )
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .off)
        XCTAssertThrowsError(try serverView.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
    }

    func testSetMCPAccessLevelFailsClosedWhenStateSaveFails() async throws {
        try XCTSkipIf(geteuid() == 0, "POSIX permission failure simulation requires non-root user.")

        let workspace = try makeTempDirectory(prefix: "AppStoreMCPStateSaveFail")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Repo", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try writeUTF8("# Repo\n", to: "README.md", in: root)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: root))
        await store.lastMonitoringTask?.value

        // Pre-create writable MCP directory while locking AppSupport so state.json cannot be replaced.
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        let mcpDir = serverView.accessFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: mcpDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupport.path)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: appSupport.path)

        // Exclusions update must roll back when state.json cannot be saved.
        let originalExclusions = try XCTUnwrap(store.library(for: lib.id)).exclusions
        XCTAssertFalse(store.updateLibraryExclusions(id: lib.id, exclusions: ["secrets"]))
        XCTAssertEqual(store.library(for: lib.id)?.exclusions, originalExclusions)
        XCTAssertEqual(store.statusBanner?.kind, .warning)

        // Even if in-memory exclusions diverge from state.json, non-off grant must fail closed.
        store.libraries[0].exclusions = ["secrets"]
        XCTAssertFalse(store.setMCPAccessLevel(.readWrite, for: lib.id))
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(try serverView.sharedLibraries().isEmpty)
        XCTAssertThrowsError(try serverView.authorize(libraryID: lib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }

        // Restore AppSupport permissions -> saving state.json + granting now succeeds with intended exclusions.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupport.path)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))
        let authorized = try serverView.authorize(libraryID: lib.id, write: true)
        XCTAssertEqual(authorized.exclusions, ["secrets"])
    }

    func testRemoveLibraryAbortsWhenStateAndRevokeFailWithoutHidingActiveGrant() async throws {
        try XCTSkipIf(geteuid() == 0, "POSIX permission failure simulation requires non-root user.")

        let workspace = try makeTempDirectory(prefix: "AppStoreMCPRemoveFail")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("SharedA", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        _ = try writeUTF8("# Doc\n", to: "doc.md", in: rootA)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let libA = try XCTUnwrap(store.addLibrary(url: rootA))
        await store.lastMonitoringTask?.value
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libA.id))

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        let mcpDir = serverView.accessFileURL.deletingLastPathComponent()

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupport.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
        }

        // Case 1: Both AppSupport (state.json) and MCP (access.json) are unwritable.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: mcpDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: appSupport.path)

        store.removeLibrary(id: libA.id)

        // Must NOT hide the library or its active grant, and must NOT report removal success.
        XCTAssertNotNil(store.library(for: libA.id))
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .readWrite)
        XCTAssertEqual(store.mcpGrantStatus(for: libA.id), .active(.readWrite))
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertFalse(store.statusBanner?.message.hasPrefix("Removed") == true)
        XCTAssertNoThrow(try serverView.authorize(libraryID: libA.id, write: true))

        // Case 2: MCP is writable (revocation succeeds) while AppSupport stays unwritable (state save fails).
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
        store.removeLibrary(id: libA.id)

        // Library stays visible matching state.json on disk, grant is truthfully Off, and banner reports failure.
        XCTAssertNotNil(store.library(for: libA.id))
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .off)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertFalse(store.statusBanner?.message.hasPrefix("Removed") == true)
        XCTAssertThrowsError(try serverView.authorize(libraryID: libA.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }

        // Case 3: Restore AppSupport permissions -> removal succeeds cleanly.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupport.path)
        store.removeLibrary(id: libA.id)
        await store.lastRemoveLibraryTask?.value
        XCTAssertNil(store.library(for: libA.id))
        XCTAssertEqual(store.statusBanner?.kind, .info)
    }

    func testCorruptGrantStoreKeepsUnsharedLibrariesUsableAndUnreadableGrantAbortsUntilReset() async throws {
        try XCTSkipIf(geteuid() == 0, "POSIX permission failure simulation requires non-root user.")

        let workspace = try makeTempDirectory(prefix: "AppStoreMCPCorruptUsability")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootAMoved = workspace.appendingPathComponent("AlphaMoved", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Beta", isDirectory: true)
        let rootC = workspace.appendingPathComponent("Gamma", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [rootA, rootAMoved, rootB, rootC] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = try writeUTF8("# Doc\n", to: "doc.md", in: dir)
        }

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let libA = try XCTUnwrap(store.addLibrary(url: rootA))
        let libB = try XCTUnwrap(store.addLibrary(url: rootB))
        await store.lastMonitoringTask?.value

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        try FileManager.default.createDirectory(
            at: serverView.accessFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        // Subcase A: Structurally corrupt access.json -> already fail-closed; unshared libraries remain usable.
        try Data("{not valid json".utf8).write(to: serverView.accessFileURL, options: .atomic)
        store.refreshMCPAccessState()
        XCTAssertNotNil(store.mcpAccessStoreErrorMessage)
        XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: libA.id))

        store.reconnectLibrary(id: libA.id, to: rootAMoved)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(
            store.library(for: libA.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: rootAMoved).path
        )
        XCTAssertFalse(store.statusBanner?.message.contains("Agent access was turned off") == true)
        XCTAssertNotNil(store.mcpAccessStoreErrorMessage)

        store.removeLibrary(id: libB.id)
        await store.lastRemoveLibraryTask?.value
        XCTAssertNil(store.library(for: libB.id))
        XCTAssertNotNil(store.mcpAccessStoreErrorMessage)

        let libC = try XCTUnwrap(store.addLibrary(url: rootC))
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.mcpAccessLevel(for: libC.id), .off)

        // Reset recovers cleanly and allows explicit grants again.
        XCTAssertTrue(store.resetAllMCPAccessGrants())
        XCTAssertNil(store.mcpAccessStoreErrorMessage)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libA.id))
        XCTAssertNoThrow(try serverView.authorize(libraryID: libA.id, write: true))

        // Subcase B: Unreadable access.json (0o000) -> aborts reconnect/remove until recovered via reset.
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: serverView.accessFileURL.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: serverView.accessFileURL.path)

        let movedPath = LibraryFileSystem.canonicalDirectoryURL(for: rootAMoved).path
        store.reconnectLibrary(id: libA.id, to: rootA)
        XCTAssertEqual(store.library(for: libA.id)?.rootPath, movedPath)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertNotNil(store.mcpAccessStoreErrorMessage)

        store.removeLibrary(id: libA.id)
        XCTAssertNotNil(store.library(for: libA.id))
        XCTAssertEqual(store.statusBanner?.kind, .warning)

        // Explicit reset replaces the unreadable file atomically, restoring full usability.
        XCTAssertTrue(store.resetAllMCPAccessGrants())
        XCTAssertNil(store.mcpAccessStoreErrorMessage)
        store.reconnectLibrary(id: libA.id, to: rootA)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(
            store.library(for: libA.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: rootA).path
        )
    }

    // MARK: - 7. Sharing Sheet Live Sync, Deferred Sheet Swap & State Corruption Diagnostics

    func testStateJSONCorruptionDoesNotSurfaceAccessResetActionAndReportsWarning() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreMCPStateCorruptUX")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Repo", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try writeUTF8("# Doc\n", to: "doc.md", in: root)

        let (store, persistence) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: root))
        await store.lastMonitoringTask?.value
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))

        // Corrupt state.json while access.json remains valid -> diagnostic is .invalidState, NOT .invalidGrantState.
        try Data("{corrupted state".utf8).write(to: persistence.fileURL, options: .atomic)
        store.refreshMCPAccessState()

        XCTAssertEqual(store.mcpAccessStoreError, .invalidState)
        XCTAssertNotNil(store.mcpAccessStoreErrorMessage)
        XCTAssertFalse(store.canResetMCPAccessGrants, "state.json corruption must not offer access.json reset.")
        XCTAssertFalse(
            LibrarySharingViewLogic.canResetGrants(
                storeError: store.mcpAccessStoreError,
                storeErrorMessage: store.mcpAccessStoreErrorMessage
            )
        )
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)

        // Calling resetAllMCPAccessGrants() while state.json is invalid must NOT report misleading info success.
        XCTAssertFalse(store.resetAllMCPAccessGrants())
        XCTAssertEqual(store.mcpAccessStoreError, .invalidState)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertNotEqual(
            store.statusBanner?.message,
            "Sharing settings reset. All libraries are private in Neon Ink."
        )

        // Repair state.json, then corrupt access.json -> reset IS surfaced and succeeds.
        store.saveImmediately()
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        try Data("{corrupted grants".utf8).write(to: serverView.accessFileURL, options: .atomic)
        store.refreshMCPAccessState()

        XCTAssertEqual(store.mcpAccessStoreError, .invalidGrantState)
        XCTAssertTrue(store.canResetMCPAccessGrants)
        XCTAssertTrue(
            LibrarySharingViewLogic.canResetGrants(
                storeError: store.mcpAccessStoreError,
                storeErrorMessage: store.mcpAccessStoreErrorMessage
            )
        )
        XCTAssertTrue(store.resetAllMCPAccessGrants())
        XCTAssertNil(store.mcpAccessStoreError)
        XCTAssertNil(store.mcpAccessStoreErrorMessage)
        XCTAssertEqual(store.statusBanner?.kind, .info)
    }

    func testAccessPreviewListsOnlyPermittedPathsAndThreadsWithoutGranting() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let body = "Blue hour"
        try writeUTF8(body, to: "Iceland/Aurora.md", in: root)
        try writeUTF8("report", to: "Night.html", in: root)
        try writeUTF8(body, to: "vendor/private.md", in: root)
        try writeUTF8("hidden", to: ".hidden.md", in: root)
        let outside = try writeUTF8("outside", to: "outside.md", in: workspace)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.md"), withDestinationURL: outside)
        let before = try directorySnapshot(at: root)
        let (store, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("State"))
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        await store.lastMonitoringTask?.value
        let id = DocumentID(libraryID: library.id, relativePath: "Iceland/Aurora.md")
        let hiddenID = DocumentID(libraryID: library.id, relativePath: "vendor/private.md")
        let anchor = try XCTUnwrap(TextQuoteAnchor.capture(in: body, range: NSRange(location: 0, length: 4),
                                                           surface: .markdownSource,
                                                           revision: DocumentRevisionHasher.sha256Hex(data: Data(body.utf8))))
        _ = try await store.sharedCommentStore.startThread(documentID: id, anchor: anchor, body: "One")
        _ = try await store.sharedCommentStore.startThread(documentID: hiddenID, anchor: anchor, body: "Two")
        _ = try await store.privateNoteStore.createNote(documentID: id, anchor: anchor, body: "Personal")
        let preview = try await LibraryAccessPreview.load(library, comments: store.sharedCommentStore)
        XCTAssertEqual(preview.included, ["Iceland/Aurora.md", "Night.html"])
        XCTAssertEqual(preview.excluded, ["vendor/"])
        XCTAssertEqual(preview.sharedThreadCount, 1)
        XCTAssertEqual(preview.sharedThreadPaths, ["Iceland/Aurora.md"])
        XCTAssertFalse(store.agentServer.enabled)
        XCTAssertEqual(store.mcpGrantStatus(for: library.id), .off)
        XCTAssertEqual(try directorySnapshot(at: root), before)

        try FileManager.default.moveItem(at: root, to: workspace.appendingPathComponent("Original"))
        try writeUTF8("replacement", to: "Iceland/Aurora.md", in: root)
        XCTAssertFalse(store.setMCPAccessLevel(.readWrite, for: library.id, preview: preview))
        XCTAssertEqual(store.mcpGrantStatus(for: library.id), .off)
        do {
            _ = try await LibraryAccessPreview.load(library, comments: store.sharedCommentStore)
            XCTFail("The original preview must not follow a replacement folder.")
        } catch { XCTAssertTrue(error is MCPReadError) }
    }

    func testRuleEditsAreAtomicAndClearRestoresAnEditedRule() {
        var rules = ExclusionRuleEditor(draft: LibraryExclusionsDraft(patterns: ["vendor", "archive"]))
        rules.edit("archive")
        rules.input = "Iceland/Drafts, ../other"
        rules.apply()
        XCTAssertEqual(rules.draft.patterns, ["vendor", "archive"])
        XCTAssertTrue(rules.isEditing)
        rules.clear()
        XCTAssertEqual(try rules.proposal.get().patterns, ["vendor", "archive"])
        rules.edit("archive")
        rules.input = "Iceland/Drafts, *.generated.html"
        rules.apply()
        XCTAssertFalse(rules.isEditing)
        XCTAssertEqual(rules.draft.patterns, ["vendor", "Iceland/Drafts", "*.generated.html"])
    }

    func testExclusionPreviewCoversNoMatchesOneFolderEveryDocumentAndBroaderScope() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        try writeUTF8("one", to: "Iceland/Aurora.md", in: root)
        try writeUTF8("two", to: "Iceland/Lagoon.md", in: root)
        try writeUTF8("three", to: "Report.html", in: root)
        try writeUTF8("four", to: "vendor/old.md", in: root)
        let original = try directorySnapshot(at: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["vendor", "unused"])
        let current = try await ExclusionInventory.load(library)
        let none = try await current.impact(saved: library.exclusions, proposed: library.exclusions + ["nothing"])
        XCTAssertEqual(none.newlyExcluded.count, 0)
        XCTAssertFalse(none.couldBroadenAccess)
        let folder = try await current.impact(saved: library.exclusions, proposed: library.exclusions + ["Iceland"])
        XCTAssertEqual(folder.newlyExcluded.sample, ["Iceland/Aurora.md", "Iceland/Lagoon.md"])
        XCTAssertEqual(folder.remaining, 1)
        let all = try await current.impact(saved: library.exclusions, proposed: library.exclusions + ["*"])
        XCTAssertEqual(all.newlyExcluded.count, 3)
        XCTAssertEqual(all.remaining, 0)
        var changed = library
        changed.exclusions = ExclusionInventory.scanRules(saved: library.exclusions, proposed: ["unused"])
        let expanded = try await ExclusionInventory.load(changed)
        let gained = try await expanded.impact(saved: library.exclusions, proposed: ["unused"])
        XCTAssertTrue(gained.couldBroadenAccess)
        XCTAssertEqual(gained.newlyIncluded.sample, ["vendor/old.md"])
        changed.exclusions = ["vendor"]
        let alsoExpanded = try await ExclusionInventory.load(changed)
        let future = try await alsoExpanded.impact(saved: library.exclusions, proposed: ["vendor"])
        XCTAssertTrue(future.couldBroadenAccess)
        XCTAssertEqual(future.newlyIncluded.count, 0)
        XCTAssertEqual(try directorySnapshot(at: root), original)
    }

    func testSharingSheetSelectionSyncAndNestedExclusionsPreserveTheScopeBoundary() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreMCPSharingUI")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try writeUTF8("# Plan\n", to: "plan.md", in: root)

        let (store, _) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: root))
        await store.lastMonitoringTask?.value

        // Repro 1: Open while .readWrite -> access.json corrupts -> Reset Sharing Settings clears error & status becomes .off.
        // Synced selection must drop back to .off and canSave must be false immediately after reset.
        let initialSelection = LibrarySharingViewLogic.syncedSelectedLevel(
            grantStatus: .active(.readWrite),
            isOffline: false,
            storeErrorMessage: nil
        )
        XCTAssertEqual(initialSelection, .readWrite)
        XCTAssertFalse(
            LibrarySharingViewLogic.canSave(
                selectedLevel: initialSelection,
                grantStatus: .active(.readWrite),
                isOffline: false,
                storeErrorMessage: nil
            )
        )

        let duringCorrupt = LibrarySharingViewLogic.syncedSelectedLevel(
            grantStatus: .off,
            isOffline: false,
            storeErrorMessage: MCPAccessError.invalidGrantState.localizedDescription
        )
        XCTAssertEqual(duringCorrupt, .off)
        XCTAssertFalse(
            LibrarySharingViewLogic.canSave(
                selectedLevel: duringCorrupt,
                grantStatus: .off,
                isOffline: false,
                storeErrorMessage: MCPAccessError.invalidGrantState.localizedDescription
            )
        )

        let afterReset = LibrarySharingViewLogic.syncedSelectedLevel(
            grantStatus: .off,
            isOffline: false,
            storeErrorMessage: nil
        )
        XCTAssertEqual(afterReset, .off)
        XCTAssertFalse(
            LibrarySharingViewLogic.canSave(
                selectedLevel: afterReset,
                grantStatus: .off,
                isOffline: false,
                storeErrorMessage: nil
            ),
            "After resetting grants to Off, Save Access must stay disabled until the user selects a new level."
        )

        // Repro 2: Open while .readWrite -> folder goes offline -> selection moves to .off (not stuck on disabled .readWrite),
        // and Save Access is immediately enabled so the user can turn the paused grant Off.
        let offlineStatus: MCPGrantStatus = .inactiveRootUnavailable(configuredLevel: .readWrite)
        let afterOffline = LibrarySharingViewLogic.syncedSelectedLevel(
            grantStatus: offlineStatus,
            isOffline: true,
            storeErrorMessage: nil
        )
        XCTAssertEqual(afterOffline, .off)
        XCTAssertTrue(LibrarySharingViewLogic.folderUnavailable(grantStatus: offlineStatus, isOffline: true))
        XCTAssertTrue(
            LibrarySharingViewLogic.canSave(
                selectedLevel: afterOffline,
                grantStatus: offlineStatus,
                isOffline: true,
                storeErrorMessage: nil
            )
        )
        XCTAssertFalse(
            LibrarySharingViewLogic.canSave(
                selectedLevel: .readWrite,
                grantStatus: offlineStatus,
                isOffline: true,
                storeErrorMessage: nil
            )
        )

        // Exclusions now opens inside Agent Access. Editing it must not dismiss the
        // underlying permission choice or allow a grant using the previous preview.
        store.openSharingSettings(for: lib.id)
        XCTAssertEqual(store.sharingEditorLibrary?.id, lib.id)
        XCTAssertNil(store.exclusionsEditorLibrary)
        let registered = try XCTUnwrap(store.library(for: lib.id))
        let preview = try await LibraryAccessPreview.load(registered, comments: store.sharedCommentStore)
        XCTAssertEqual(preview.included, ["plan.md"])
        XCTAssertTrue(store.updateLibraryExclusions(id: lib.id, exclusions: registered.exclusions + ["plan.md"]))
        XCTAssertEqual(store.sharingEditorLibrary?.id, lib.id)
        XCTAssertFalse(store.setMCPAccessLevel(.readWrite, for: lib.id, preview: preview))
        XCTAssertTrue(store.statusBanner?.message.contains("“Project”") == true)
        XCTAssertTrue(store.statusBanner?.message.contains("Check which files agents can access") == true)
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .off)
        let refreshed = try XCTUnwrap(store.library(for: lib.id))
        let updated = try await LibraryAccessPreview.load(refreshed, comments: store.sharedCommentStore)
        XCTAssertEqual(updated.excluded, ["plan.md"])
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id, preview: updated))
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .active(.readOnly))
        store.removeLibrary(id: lib.id)
        await store.lastRemoveLibraryTask?.value
        XCTAssertNil(store.sharingEditorLibrary)
        XCTAssertNil(store.exclusionsEditorLibrary)
    }
}
