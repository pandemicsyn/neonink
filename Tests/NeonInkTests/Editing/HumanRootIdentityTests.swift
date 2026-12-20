import Darwin
import Foundation
@testable import NeonInkCore
import os
import XCTest

final class HumanRootIdentityTests: XCTestCase {
    private var tempRoot: URL!
    private var stateURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkHumanRootIdentityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base

        let stateDir = base.appendingPathComponent("AppState", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        stateURL = stateDir.appendingPathComponent("state.json", isDirectory: false)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    @discardableResult
    private func writeBytes(_ data: Data, relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    private func persistLibrary(_ library: LibraryRecord) throws {
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(AppStateSnapshot(libraries: [library]))
    }

    private func allEntries(in root: URL) throws -> [String] {
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: root)
        return try FileManager.default.subpathsOfDirectory(atPath: canonical.path).sorted()
    }

    private func sha256(_ data: Data) -> String {
        DocumentRevisionHasher.sha256Hex(data: data)
    }

    // MARK: - Swapped Root Before Open / Save / Verify (Byte-Identical Plan)

    func testPreOperationSwappedRootWithByteIdenticalPlanRejectedByReadSaveAndVerifier() throws {
        let rootPathURL = tempRoot.appendingPathComponent("WorkspaceA", isDirectory: true)
        let movedOriginalURL = tempRoot.appendingPathComponent("WorkspaceA-MovedAside", isDirectory: true)
        let stagingUnrelatedURL = tempRoot.appendingPathComponent("WorkspaceB-Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: rootPathURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingUnrelatedURL, withIntermediateDirectories: true)

        let planBytes = Data("# Migration Plan\n\nRoll back using snapshot restore.\n".utf8)
        let expectedRevision = sha256(planBytes)
        _ = try writeBytes(planBytes, relativePath: "plan.md", in: rootPathURL)
        _ = try writeBytes(planBytes, relativePath: "plan.md", in: stagingUnrelatedURL)

        let identityA = try XCTUnwrap(LibraryRootIdentity.capture(at: rootPathURL))
        let library = LibraryRecord(
            id: UUID(),
            displayName: "Migration",
            rootPath: rootPathURL.path,
            rootIdentity: identityA
        )
        try persistLibrary(library)

        // Swap folder A aside and place unrelated folder B with byte-identical plan.md
        // at the exact same root path BEFORE read, save, or review verification runs.
        try FileManager.default.moveItem(at: rootPathURL, to: movedOriginalURL)
        try FileManager.default.moveItem(at: stagingUnrelatedURL, to: rootPathURL)

        let identityB = try XCTUnwrap(LibraryRootIdentity.capture(at: rootPathURL))
        XCTAssertNotEqual(identityA, identityB)

        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(
            libraryID: library.id,
            stateURL: stateURL
        )

        // 1. HumanMarkdownReadService.read must reject the swapped root.
        XCTAssertThrowsError(
            try HumanMarkdownReadService.read(
                library: library,
                path: "plan.md",
                maxBytes: 1024 * 1024,
                stateURL: stateURL
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: library.id))
        }

        // 2. HumanMarkdownReadService.verifiedRegularFileIdentity must refuse to resolve B's inode.
        XCTAssertNil(
            HumanMarkdownReadService.verifiedRegularFileIdentity(
                library: library,
                path: "plan.md",
                reauthorize: reauthorize
            )
        )

        // 3. HumanMarkdownSaveService.save must reject and leave folder B and folder A untouched.
        let attemptedEdit = Data("# Migration Plan\n\nOverwritten into wrong folder.\n".utf8)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: library,
                path: "plan.md",
                expectedRevision: expectedRevision,
                data: attemptedEdit,
                stateURL: stateURL,
                reauthorize: reauthorize
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: library.id))
        }
        XCTAssertEqual(try Data(contentsOf: rootPathURL.appendingPathComponent("plan.md")), planBytes)
        XCTAssertEqual(try Data(contentsOf: movedOriginalURL.appendingPathComponent("plan.md")), planBytes)
        XCTAssertEqual(try allEntries(in: rootPathURL), ["plan.md"])

        // 4. ReviewDocumentVerifier.verify must reject approving against swapped folder B.
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(
                documentID: docID,
                in: library,
                expectedRevision: expectedRevision
            ),
            .unavailable(.libraryUnavailable)
        )
    }

    func testAsymmetricCallerAndPersistedRootIdentityRejectsSwappedRoot() throws {
        let rootPathURL = tempRoot.appendingPathComponent("AsymmetricRoot", isDirectory: true)
        let movedOriginalURL = tempRoot.appendingPathComponent("AsymmetricRoot-Old", isDirectory: true)
        let unrelatedURL = tempRoot.appendingPathComponent("AsymmetricRoot-New", isDirectory: true)
        try FileManager.default.createDirectory(at: rootPathURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelatedURL, withIntermediateDirectories: true)

        let planBytes = Data("# Plan\n\nIdentical bytes.\n".utf8)
        let revision = sha256(planBytes)
        _ = try writeBytes(planBytes, relativePath: "plan.md", in: rootPathURL)
        _ = try writeBytes(planBytes, relativePath: "plan.md", in: unrelatedURL)

        let identityA = try XCTUnwrap(LibraryRootIdentity.capture(at: rootPathURL))
        let libraryID = UUID()
        let boundLibrary = LibraryRecord(
            id: libraryID,
            displayName: "Bound",
            rootPath: rootPathURL.path,
            rootIdentity: identityA
        )
        let legacyCallerLibrary = LibraryRecord(
            id: libraryID,
            displayName: "Bound",
            rootPath: rootPathURL.path,
            rootIdentity: nil
        )

        try FileManager.default.moveItem(at: rootPathURL, to: movedOriginalURL)
        try FileManager.default.moveItem(at: unrelatedURL, to: rootPathURL)

        // Case A: Caller lacks rootIdentity (nil), persisted state carries identityA.
        try persistLibrary(boundLibrary)
        let persistedReauthorize = HumanMarkdownReadService.makeStateReauthorizer(
            libraryID: libraryID,
            stateURL: stateURL
        )

        XCTAssertThrowsError(
            try HumanMarkdownReadService.read(
                library: legacyCallerLibrary,
                path: "plan.md",
                maxBytes: 1024 * 1024,
                stateURL: stateURL
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: libraryID))
        }
        XCTAssertNil(
            HumanMarkdownReadService.verifiedRegularFileIdentity(
                library: legacyCallerLibrary,
                path: "plan.md",
                reauthorize: persistedReauthorize
            )
        )
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: legacyCallerLibrary,
                path: "plan.md",
                expectedRevision: revision,
                data: Data("# Should Not Write\n".utf8),
                stateURL: stateURL,
                reauthorize: persistedReauthorize
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: libraryID))
        }

        // Case B: Caller carries identityA, persisted state is legacy (rootIdentity == nil).
        try persistLibrary(legacyCallerLibrary)
        let legacyReauthorize = HumanMarkdownReadService.makeStateReauthorizer(
            libraryID: libraryID,
            stateURL: stateURL
        )

        XCTAssertThrowsError(
            try HumanMarkdownReadService.read(
                library: boundLibrary,
                path: "plan.md",
                maxBytes: 1024 * 1024,
                stateURL: stateURL
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: libraryID))
        }
        XCTAssertNil(
            HumanMarkdownReadService.verifiedRegularFileIdentity(
                library: boundLibrary,
                path: "plan.md",
                reauthorize: legacyReauthorize
            )
        )
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: boundLibrary,
                path: "plan.md",
                expectedRevision: revision,
                data: Data("# Should Not Write\n".utf8),
                stateURL: stateURL,
                reauthorize: legacyReauthorize
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: libraryID))
        }

        XCTAssertEqual(try Data(contentsOf: rootPathURL.appendingPathComponent("plan.md")), planBytes)
    }

    // MARK: - Positive Controls: Legacy Nil, Stable Folder Move, VolumeUUID Remount

    func testNilLegacyRootIdentityPreservesCompatibilityAcrossReadSaveAndVerifier() throws {
        let rootURL = tempRoot.appendingPathComponent("LegacyFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let originalBytes = Data("# Legacy Plan\n\nOriginal content.\n".utf8)
        let updatedBytes = Data("# Legacy Plan\n\nUpdated content.\n".utf8)
        let originalRevision = sha256(originalBytes)
        _ = try writeBytes(originalBytes, relativePath: "plan.md", in: rootURL)

        let legacyLibrary = LibraryRecord(
            id: UUID(),
            displayName: "Legacy",
            rootPath: rootURL.path,
            rootIdentity: nil
        )
        try persistLibrary(legacyLibrary)
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(
            libraryID: legacyLibrary.id,
            stateURL: stateURL
        )

        let readResult = try HumanMarkdownReadService.read(
            library: legacyLibrary,
            path: "plan.md",
            maxBytes: 1024 * 1024,
            stateURL: stateURL
        )
        XCTAssertEqual(readResult.data, originalBytes)
        XCTAssertEqual(readResult.revision, originalRevision)

        XCTAssertNotNil(
            HumanMarkdownReadService.verifiedRegularFileIdentity(
                library: legacyLibrary,
                path: "plan.md",
                reauthorize: reauthorize
            )
        )

        let docID = DocumentID(libraryID: legacyLibrary.id, relativePath: "plan.md")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(
                documentID: docID,
                in: legacyLibrary,
                expectedRevision: originalRevision
            ),
            .matches(revision: originalRevision, canonicalPath: "plan.md")
        )

        let saveResult = try HumanMarkdownSaveService.save(
            library: legacyLibrary,
            path: "plan.md",
            expectedRevision: originalRevision,
            data: updatedBytes,
            stateURL: stateURL,
            reauthorize: reauthorize
        )
        XCTAssertTrue(saveResult.applied)
        XCTAssertEqual(saveResult.revision, sha256(updatedBytes))
        XCTAssertEqual(try Data(contentsOf: rootURL.appendingPathComponent("plan.md")), updatedBytes)
    }

    func testSameFolderMovePreservingRootIdentitySucceedsAcrossReadSaveAndVerifier() throws {
        let originalRootURL = tempRoot.appendingPathComponent("OriginalLocation", isDirectory: true)
        let movedRootURL = tempRoot.appendingPathComponent("MovedLocation", isDirectory: true)
        try FileManager.default.createDirectory(at: originalRootURL, withIntermediateDirectories: true)

        let originalBytes = Data("# Moved Plan\n\nStable inode.\n".utf8)
        let updatedBytes = Data("# Moved Plan\n\nSaved after move.\n".utf8)
        let originalRevision = sha256(originalBytes)
        _ = try writeBytes(originalBytes, relativePath: "plan.md", in: originalRootURL)

        let boundIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: originalRootURL))
        try FileManager.default.moveItem(at: originalRootURL, to: movedRootURL)

        let movedLibrary = LibraryRecord(
            id: UUID(),
            displayName: "MovedProject",
            rootPath: movedRootURL.path,
            rootIdentity: boundIdentity
        )
        try persistLibrary(movedLibrary)
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(
            libraryID: movedLibrary.id,
            stateURL: stateURL
        )

        let readResult = try HumanMarkdownReadService.read(
            library: movedLibrary,
            path: "plan.md",
            maxBytes: 1024 * 1024,
            stateURL: stateURL
        )
        XCTAssertEqual(readResult.data, originalBytes)
        XCTAssertEqual(readResult.revision, originalRevision)

        XCTAssertNotNil(
            HumanMarkdownReadService.verifiedRegularFileIdentity(
                library: movedLibrary,
                path: "plan.md",
                reauthorize: reauthorize
            )
        )

        let docID = DocumentID(libraryID: movedLibrary.id, relativePath: "plan.md")
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(
                documentID: docID,
                in: movedLibrary,
                expectedRevision: originalRevision
            ),
            .matches(revision: originalRevision, canonicalPath: "plan.md")
        )

        let saveResult = try HumanMarkdownSaveService.save(
            library: movedLibrary,
            path: "plan.md",
            expectedRevision: originalRevision,
            data: updatedBytes,
            stateURL: stateURL,
            reauthorize: reauthorize
        )
        XCTAssertTrue(saveResult.applied)
        XCTAssertEqual(saveResult.revision, sha256(updatedBytes))
        XCTAssertEqual(try Data(contentsOf: movedRootURL.appendingPathComponent("plan.md")), updatedBytes)
    }

    func testVolumeUUIDRemountSemanticsSucceedsOnDevChangeAndRejectsWrongVolume() throws {
        let rootURL = tempRoot.appendingPathComponent("RemountFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let originalBytes = Data("# Remount Plan\n\nVolume UUID semantics.\n".utf8)
        let updatedBytes = Data("# Remount Plan\n\nSaved after remount.\n".utf8)
        let originalRevision = sha256(originalBytes)
        _ = try writeBytes(originalBytes, relativePath: "plan.md", in: rootURL)

        let realIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: rootURL))
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: rootURL)
        let dirFD = Darwin.open(canonicalRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(dirFD, 0)
        defer { if dirFD >= 0 { _ = Darwin.close(dirFD) } }
        XCTAssertEqual(PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: dirFD), realIdentity)

        // 1. Positive control: same inode + same volumeUUID with changed st_dev (remounted volume).
        if let realVolumeUUID = realIdentity.volumeUUID {
            let remountedIdentity = LibraryRootIdentity(
                systemNumber: realIdentity.systemNumber &+ 1,
                fileNumber: realIdentity.fileNumber,
                volumeUUID: realVolumeUUID
            )
            let remountedLibrary = LibraryRecord(
                id: UUID(),
                displayName: "Remounted",
                rootPath: rootURL.path,
                rootIdentity: remountedIdentity
            )
            try persistLibrary(remountedLibrary)
            let remountReauthorize = HumanMarkdownReadService.makeStateReauthorizer(
                libraryID: remountedLibrary.id,
                stateURL: stateURL
            )

            let readResult = try HumanMarkdownReadService.read(
                library: remountedLibrary,
                path: "plan.md",
                maxBytes: 1024 * 1024,
                stateURL: stateURL
            )
            XCTAssertEqual(readResult.data, originalBytes)

            XCTAssertNotNil(
                HumanMarkdownReadService.verifiedRegularFileIdentity(
                    library: remountedLibrary,
                    path: "plan.md",
                    reauthorize: remountReauthorize
                )
            )

            let docID = DocumentID(libraryID: remountedLibrary.id, relativePath: "plan.md")
            XCTAssertEqual(
                ReviewDocumentVerifier.verify(
                    documentID: docID,
                    in: remountedLibrary,
                    expectedRevision: originalRevision
                ),
                .matches(revision: originalRevision, canonicalPath: "plan.md")
            )

            let saveResult = try HumanMarkdownSaveService.save(
                library: remountedLibrary,
                path: "plan.md",
                expectedRevision: originalRevision,
                data: updatedBytes,
                stateURL: stateURL,
                reauthorize: remountReauthorize
            )
            XCTAssertTrue(saveResult.applied)
            XCTAssertEqual(try Data(contentsOf: rootURL.appendingPathComponent("plan.md")), updatedBytes)

            // Restore original bytes for negative checks below.
            _ = try writeBytes(originalBytes, relativePath: "plan.md", in: rootURL)

            // 2. Negative control: same st_dev + same inode, DIFFERENT volumeUUID must be rejected.
            let distinctVolumeUUID = realVolumeUUID == "11111111-2222-3333-4444-555555555555"
                ? "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
                : "11111111-2222-3333-4444-555555555555"
            let wrongVolumeIdentity = LibraryRootIdentity(
                systemNumber: realIdentity.systemNumber,
                fileNumber: realIdentity.fileNumber,
                volumeUUID: distinctVolumeUUID
            )
            let wrongVolumeLibrary = LibraryRecord(
                id: UUID(),
                displayName: "WrongVolume",
                rootPath: rootURL.path,
                rootIdentity: wrongVolumeIdentity
            )
            try persistLibrary(wrongVolumeLibrary)
            let wrongVolReauthorize = HumanMarkdownReadService.makeStateReauthorizer(
                libraryID: wrongVolumeLibrary.id,
                stateURL: stateURL
            )

            XCTAssertThrowsError(
                try HumanMarkdownReadService.read(
                    library: wrongVolumeLibrary,
                    path: "plan.md",
                    maxBytes: 1024 * 1024,
                    stateURL: stateURL
                )
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: wrongVolumeLibrary.id))
            }
            XCTAssertNil(
                HumanMarkdownReadService.verifiedRegularFileIdentity(
                    library: wrongVolumeLibrary,
                    path: "plan.md",
                    reauthorize: wrongVolReauthorize
                )
            )
            XCTAssertEqual(
                ReviewDocumentVerifier.verify(
                    documentID: DocumentID(libraryID: wrongVolumeLibrary.id, relativePath: "plan.md"),
                    in: wrongVolumeLibrary,
                    expectedRevision: originalRevision
                ),
                .unavailable(.libraryUnavailable)
            )
            XCTAssertThrowsError(
                try HumanMarkdownSaveService.save(
                    library: wrongVolumeLibrary,
                    path: "plan.md",
                    expectedRevision: originalRevision,
                    data: updatedBytes,
                    stateURL: stateURL,
                    reauthorize: wrongVolReauthorize
                )
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: wrongVolumeLibrary.id))
            }
            XCTAssertEqual(try Data(contentsOf: rootURL.appendingPathComponent("plan.md")), originalBytes)
        }

        // 3. No-volumeUUID fallback: matching (st_dev, st_ino) succeeds; changed st_dev fails closed.
        let matchingDevInoOnly = LibraryRootIdentity(
            systemNumber: realIdentity.systemNumber,
            fileNumber: realIdentity.fileNumber,
            volumeUUID: nil
        )
        let devInoLibrary = LibraryRecord(
            id: UUID(),
            displayName: "DevInoOnly",
            rootPath: rootURL.path,
            rootIdentity: matchingDevInoOnly
        )
        try persistLibrary(devInoLibrary)
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(
                documentID: DocumentID(libraryID: devInoLibrary.id, relativePath: "plan.md"),
                in: devInoLibrary,
                expectedRevision: originalRevision
            ),
            .matches(revision: originalRevision, canonicalPath: "plan.md")
        )
        let fallbackRead = try HumanMarkdownReadService.read(
            library: devInoLibrary,
            path: "plan.md",
            maxBytes: 1024 * 1024,
            stateURL: stateURL
        )
        XCTAssertEqual(fallbackRead.data, originalBytes)

        let mismatchedDevNoUUID = LibraryRootIdentity(
            systemNumber: realIdentity.systemNumber &+ 1,
            fileNumber: realIdentity.fileNumber,
            volumeUUID: nil
        )
        let mismatchedDevLibrary = LibraryRecord(
            id: UUID(),
            displayName: "MismatchedDev",
            rootPath: rootURL.path,
            rootIdentity: mismatchedDevNoUUID
        )
        try persistLibrary(mismatchedDevLibrary)
        let mismatchedReauthorize = HumanMarkdownReadService.makeStateReauthorizer(
            libraryID: mismatchedDevLibrary.id,
            stateURL: stateURL
        )
        XCTAssertThrowsError(
            try HumanMarkdownReadService.read(
                library: mismatchedDevLibrary,
                path: "plan.md",
                maxBytes: 1024 * 1024,
                stateURL: stateURL
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: mismatchedDevLibrary.id))
        }
        XCTAssertEqual(
            ReviewDocumentVerifier.verify(
                documentID: DocumentID(libraryID: mismatchedDevLibrary.id, relativePath: "plan.md"),
                in: mismatchedDevLibrary,
                expectedRevision: originalRevision
            ),
            .unavailable(.libraryUnavailable)
        )
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: mismatchedDevLibrary,
                path: "plan.md",
                expectedRevision: originalRevision,
                data: updatedBytes,
                stateURL: stateURL,
                reauthorize: mismatchedReauthorize
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: mismatchedDevLibrary.id))
        }
    }

    // MARK: - Mid-Flight Persisted Identity Rebind During Save

    func testMidFlightReboundPersistedRootIdentityRejectedBeforeCommit() throws {
        let rootA = tempRoot.appendingPathComponent("MidFlightA", isDirectory: true)
        let rootB = tempRoot.appendingPathComponent("MidFlightB", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let originalBytes = Data("# Mid-flight Plan\n\nOriginal.\n".utf8)
        let expectedRevision = sha256(originalBytes)
        _ = try writeBytes(originalBytes, relativePath: "plan.md", in: rootA)

        let identityA = try XCTUnwrap(LibraryRootIdentity.capture(at: rootA))
        let identityB = try XCTUnwrap(LibraryRootIdentity.capture(at: rootB))
        XCTAssertNotEqual(identityA, identityB)

        let libraryID = UUID()
        let initialLibrary = LibraryRecord(
            id: libraryID,
            displayName: "MidFlight",
            rootPath: rootA.path,
            rootIdentity: identityA
        )
        let reboundLibrary = LibraryRecord(
            id: libraryID,
            displayName: "MidFlight",
            rootPath: rootA.path,
            rootIdentity: identityB
        )

        let rebound = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: initialLibrary,
                path: "plan.md",
                expectedRevision: expectedRevision,
                data: Data("# Mid-flight Plan\n\nShould abort.\n".utf8),
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    rebound.withLock { $0 = true }
                }),
                reauthorize: {
                    rebound.withLock { $0 } ? reboundLibrary : initialLibrary
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: libraryID))
        }

        XCTAssertEqual(try Data(contentsOf: rootA.appendingPathComponent("plan.md")), originalBytes)
        XCTAssertEqual(try allEntries(in: rootA), ["plan.md"])
    }
}
