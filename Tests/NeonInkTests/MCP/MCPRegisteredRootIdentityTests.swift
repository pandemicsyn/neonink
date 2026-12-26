import Foundation
@testable import NeonInkCore
import XCTest

final class MCPRegisteredRootIdentityTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "MCPRegisteredRootIdentity") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func saveLibraries(_ libraries: [LibraryRecord], to stateURL: URL) throws {
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(AppStateSnapshot(libraries: libraries))
    }

    private func distinctVolumeUUID(from current: String) -> String {
        current == "11111111-2222-3333-4444-555555555555"
            ? "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
            : "11111111-2222-3333-4444-555555555555"
    }

    // MARK: - 1. Fresh-Grant Denial After Swap

    func testFreshGrantDeniedAfterRootSwapForPersistedAndExpectedIdentity() throws {
        let workspace = try makeTempDirectory(prefix: "MCPFreshGrantSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootURL = workspace.appendingPathComponent("Project", isDirectory: true)
        let movedOriginalURL = workspace.appendingPathComponent("Project-Original", isDirectory: true)
        let unrelatedStagingURL = workspace.appendingPathComponent("Unrelated-Staging", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)

        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedStagingURL, withIntermediateDirectories: true)

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: rootURL)
        let identityA = try XCTUnwrap(LibraryRootIdentity.capture(at: canonicalRoot))

        let boundLibrary = LibraryRecord(
            displayName: "Project",
            rootPath: canonicalRoot.path,
            rootIdentity: identityA
        )
        try saveLibraries([boundLibrary], to: stateURL)

        // Swap folder A out and move unrelated folder B into the exact same path before grant creation.
        try FileManager.default.moveItem(at: canonicalRoot, to: movedOriginalURL)
        try FileManager.default.moveItem(at: unrelatedStagingURL, to: canonicalRoot)

        let identityB = try XCTUnwrap(LibraryRootIdentity.capture(at: canonicalRoot))
        XCTAssertNotEqual(identityA, identityB)

        let store = MCPAccessStore(stateURL: stateURL)

        // Direct Core grant creation (matching: nil) must reject the swapped root.
        XCTAssertThrowsError(try store.setAccessLevel(.readOnly, for: boundLibrary.id)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        // App-style grant creation (matching: boundLibrary) must also reject the swapped root.
        XCTAssertThrowsError(
            try store.setAccessLevel(.readWrite, for: boundLibrary.id, matching: boundLibrary)
        ) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: store.accessFileURL.path))
        XCTAssertTrue(try store.sharedLibraries().isEmpty)
        XCTAssertEqual(try store.accessLevel(for: boundLibrary.id), .off)
        XCTAssertThrowsError(try store.authorize(libraryID: boundLibrary.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        // Asymmetric case: persisted legacy state (rootIdentity == nil), expected carries identityA,
        // live disk has folder B -> must still fail closed.
        var legacyPersisted = boundLibrary
        legacyPersisted.rootIdentity = nil
        try saveLibraries([legacyPersisted], to: stateURL)

        XCTAssertThrowsError(
            try store.setAccessLevel(.readOnly, for: boundLibrary.id, matching: boundLibrary)
        ) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.accessFileURL.path))

        // Asymmetric case: persisted matches live folder A, expected carries identityB -> fail closed.
        try FileManager.default.removeItem(at: canonicalRoot)
        try FileManager.default.moveItem(at: movedOriginalURL, to: canonicalRoot)
        try saveLibraries([boundLibrary], to: stateURL)

        var expectedOther = boundLibrary
        expectedOther.rootIdentity = identityB
        XCTAssertThrowsError(
            try store.setAccessLevel(.readWrite, for: boundLibrary.id, matching: expectedOther)
        ) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.accessFileURL.path))
    }

    // MARK: - 2. Existing Grant vs Inconsistent Saved Identity

    func testExistingGrantRejectedWhenSavedRootIdentityIsInconsistentAndOffRevocationSucceeds() throws {
        let workspace = try makeTempDirectory(prefix: "MCPOldGrantInconsistent")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Beta", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let canonicalA = LibraryFileSystem.canonicalDirectoryURL(for: rootA)
        let canonicalB = LibraryFileSystem.canonicalDirectoryURL(for: rootB)
        let identityA = try XCTUnwrap(LibraryRootIdentity.capture(at: canonicalA))
        let identityB = try XCTUnwrap(LibraryRootIdentity.capture(at: canonicalB))
        XCTAssertNotEqual(identityA, identityB)

        let library = LibraryRecord(
            displayName: "Alpha",
            rootPath: canonicalA.path,
            rootIdentity: identityA
        )
        try saveLibraries([library], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readWrite, for: library.id, matching: library)
        XCTAssertEqual(try store.accessLevel(for: library.id), .readWrite)
        XCTAssertEqual(
            store.diagnostics(for: [library]).statusByLibraryID[library.id],
            .active(.readWrite)
        )

        // Subcase A: Saved rootIdentity points to unrelated folder B while folder A and its grant stay intact.
        var inconsistentInode = library
        inconsistentInode.rootIdentity = identityB
        try saveLibraries([inconsistentInode], to: stateURL)

        XCTAssertTrue(try store.sharedLibraries().isEmpty)
        XCTAssertTrue(try store.sharedLibraryGrants().isEmpty)
        XCTAssertEqual(try store.accessLevel(for: library.id), .off)
        XCTAssertThrowsError(try store.authorize(libraryID: library.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertThrowsError(try store.authorize(libraryID: library.id, write: true)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [inconsistentInode]).statusByLibraryID[library.id],
            .invalidatedRootMismatch(configuredLevel: .readWrite)
        )
        XCTAssertThrowsError(try store.setAccessLevel(.readOnly, for: library.id)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }

        // Subcase B: Same dev+ino as grant and live root, but different saved volumeUUID.
        if let realVolumeUUID = identityA.volumeUUID {
            var wrongVolume = library
            wrongVolume.rootIdentity = LibraryRootIdentity(
                systemNumber: identityA.systemNumber,
                fileNumber: identityA.fileNumber,
                volumeUUID: distinctVolumeUUID(from: realVolumeUUID)
            )
            try saveLibraries([wrongVolume], to: stateURL)

            XCTAssertTrue(try store.sharedLibraries().isEmpty)
            XCTAssertEqual(try store.accessLevel(for: library.id), .off)
            XCTAssertThrowsError(try store.authorize(libraryID: library.id, write: false)) { error in
                XCTAssertEqual(error as? MCPAccessError, .accessDenied)
            }
            XCTAssertEqual(
                store.diagnostics(for: [wrongVolume]).statusByLibraryID[library.id],
                .invalidatedRootMismatch(configuredLevel: .readWrite)
            )
            XCTAssertThrowsError(try store.setAccessLevel(.readOnly, for: library.id)) { error in
                XCTAssertEqual(error as? MCPAccessError, .accessDenied)
            }
        }

        // Subcase C: No volumeUUID, mismatched systemNumber.
        var wrongSystemNumber = library
        wrongSystemNumber.rootIdentity = LibraryRootIdentity(
            systemNumber: identityA.systemNumber &+ 1,
            fileNumber: identityA.fileNumber,
            volumeUUID: nil
        )
        try saveLibraries([wrongSystemNumber], to: stateURL)

        XCTAssertTrue(try store.sharedLibraries().isEmpty)
        XCTAssertEqual(try store.accessLevel(for: library.id), .off)
        XCTAssertThrowsError(try store.authorize(libraryID: library.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [wrongSystemNumber]).statusByLibraryID[library.id],
            .invalidatedRootMismatch(configuredLevel: .readWrite)
        )

        // Revoking to .off must still succeed despite the inconsistent saved identity.
        XCTAssertNoThrow(try store.setAccessLevel(.off, for: library.id))
        XCTAssertEqual(store.diagnostics(for: [wrongSystemNumber]).statusByLibraryID[library.id], .off)
    }

    // MARK: - 3. Matching Root, Sanitized Output, Grant Schema & Grant Dev/Ino Checks

    func testMatchingRootIdentityAuthorizesWithSanitizedOutputAndGrantChecks() throws {
        let workspace = try makeTempDirectory(prefix: "MCPMatchingRoot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootURL = workspace.appendingPathComponent("SharedProject", isDirectory: true)
        let movedAsideURL = workspace.appendingPathComponent("SharedProject-Old", isDirectory: true)
        let replacementURL = workspace.appendingPathComponent("Replacement", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacementURL, withIntermediateDirectories: true)

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: rootURL)
        let identityA = try XCTUnwrap(LibraryRootIdentity.capture(at: canonicalRoot))

        let library = LibraryRecord(
            displayName: "Shared Project",
            rootPath: canonicalRoot.path,
            bookmarkData: Data("private-bookmark".utf8),
            exclusions: ["./build/"],
            lastDocumentPath: "plan.md",
            readingPositions: [
                "plan.md": ReadingAnchor(
                    headingPath: ["Plan"],
                    snippet: "Private reading anchor",
                    characterOffset: 10,
                    scrollFraction: 0.25
                )
            ],
            rootIdentity: identityA
        )
        try saveLibraries([library], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readWrite, for: library.id, matching: library)

        // Sanitized output must never leak rootIdentity or app-only state.
        let authorized = try store.authorize(libraryID: library.id, write: true)
        XCTAssertEqual(authorized.id, library.id)
        XCTAssertEqual(authorized.rootPath, canonicalRoot.path)
        XCTAssertEqual(authorized.exclusions, ["build"])
        XCTAssertNil(authorized.rootIdentity)
        XCTAssertNil(authorized.bookmarkData)
        XCTAssertNil(authorized.lastDocumentPath)
        XCTAssertTrue(authorized.readingPositions.isEmpty)

        let shared = try store.sharedLibraries()
        XCTAssertEqual(shared.count, 1)
        XCTAssertNil(shared[0].rootIdentity)
        XCTAssertNil(shared[0].bookmarkData)
        XCTAssertNil(shared[0].lastDocumentPath)
        XCTAssertTrue(shared[0].readingPositions.isEmpty)

        // Schema v1 keeps root details unchanged. Only the local grant carries a sharing period ID.
        let rawGrantData = try Data(contentsOf: store.accessFileURL)
        let rawJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawGrantData) as? [String: Any])
        XCTAssertEqual((rawJSON["schemaVersion"] as? NSNumber)?.intValue, 1)
        let grantsDict = try XCTUnwrap(rawJSON["grants"] as? [String: Any])
        let entry = try XCTUnwrap(grantsDict[library.id.uuidString] as? [String: Any])
        XCTAssertEqual(entry["sharingID"] as? String, try store.sharingID(for: library.id)?.uuidString)
        XCTAssertEqual(
            Set(entry.keys),
            [
                "libraryID",
                "level",
                "boundRootPath",
                "boundCanonicalRootPath",
                "boundSystemNumber",
                "boundFileNumber",
                "sharingID",
                "updatedAt"
            ]
        )

        // Remounted volume semantics: matching volumeUUID + inode with changed st_dev allows fresh grant.
        var activeLevel: MCPAccessLevel = .readWrite
        if let realVolumeUUID = identityA.volumeUUID {
            var remounted = library
            remounted.rootIdentity = LibraryRootIdentity(
                systemNumber: identityA.systemNumber &+ 1,
                fileNumber: identityA.fileNumber,
                volumeUUID: realVolumeUUID
            )
            try saveLibraries([remounted], to: stateURL)
            try store.setAccessLevel(.readOnly, for: library.id, matching: remounted)
            activeLevel = .readOnly
            XCTAssertEqual(try store.accessLevel(for: library.id), .readOnly)
            XCTAssertNil(try store.authorize(libraryID: library.id, write: false).rootIdentity)
        }

        // Existing grant's bound dev+ino check must still reject a swapped directory even if state.json
        // was updated to the new directory's rootIdentity without re-granting.
        try FileManager.default.moveItem(at: canonicalRoot, to: movedAsideURL)
        try FileManager.default.moveItem(at: replacementURL, to: canonicalRoot)
        let identityB = try XCTUnwrap(LibraryRootIdentity.capture(at: canonicalRoot))
        XCTAssertNotEqual(identityA, identityB)

        var reboundWithoutGrant = library
        reboundWithoutGrant.rootIdentity = identityB
        try saveLibraries([reboundWithoutGrant], to: stateURL)

        XCTAssertEqual(try store.accessLevel(for: library.id), .off)
        XCTAssertThrowsError(try store.authorize(libraryID: library.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [reboundWithoutGrant]).statusByLibraryID[library.id],
            .invalidatedRootMismatch(configuredLevel: activeLevel)
        )
    }

    // MARK: - 4. Legacy Nil Root Identity Compatibility

    func testNilLegacyRootIdentityPreservesGrantAuthorizationAndSwapProtection() throws {
        let workspace = try makeTempDirectory(prefix: "MCPLegacyNilRoot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootURL = workspace.appendingPathComponent("LegacyNotes", isDirectory: true)
        let movedAsideURL = workspace.appendingPathComponent("LegacyNotes-Old", isDirectory: true)
        let replacementURL = workspace.appendingPathComponent("Replacement", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: replacementURL, withIntermediateDirectories: true)

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: rootURL)
        let legacyLibrary = LibraryRecord(
            displayName: "Legacy Notes",
            rootPath: canonicalRoot.path,
            rootIdentity: nil
        )
        try saveLibraries([legacyLibrary], to: stateURL)

        let store = MCPAccessStore(stateURL: stateURL)
        try store.setAccessLevel(.readWrite, for: legacyLibrary.id, matching: legacyLibrary)

        let authorized = try store.authorize(libraryID: legacyLibrary.id, write: true)
        XCTAssertEqual(authorized.id, legacyLibrary.id)
        XCTAssertNil(authorized.rootIdentity)
        XCTAssertEqual(try store.accessLevel(for: legacyLibrary.id), .readWrite)
        XCTAssertEqual(
            store.diagnostics(for: [legacyLibrary]).statusByLibraryID[legacyLibrary.id],
            .active(.readWrite)
        )

        // Swapping the directory still invalidates the grant via bound dev+ino checks.
        try FileManager.default.moveItem(at: canonicalRoot, to: movedAsideURL)
        try FileManager.default.moveItem(at: replacementURL, to: canonicalRoot)

        XCTAssertEqual(try store.accessLevel(for: legacyLibrary.id), .off)
        XCTAssertThrowsError(try store.authorize(libraryID: legacyLibrary.id, write: false)) { error in
            XCTAssertEqual(error as? MCPAccessError, .accessDenied)
        }
        XCTAssertEqual(
            store.diagnostics(for: [legacyLibrary]).statusByLibraryID[legacyLibrary.id],
            .invalidatedRootMismatch(configuredLevel: .readWrite)
        )

        XCTAssertNoThrow(try store.setAccessLevel(.off, for: legacyLibrary.id))
        XCTAssertEqual(store.diagnostics(for: [legacyLibrary]).statusByLibraryID[legacyLibrary.id], .off)
    }
}
