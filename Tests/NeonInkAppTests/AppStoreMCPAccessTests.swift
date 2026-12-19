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

        store.updateLibraryExclusions(id: lib.id, exclusions: ["private-drafts", "build"])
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
}
