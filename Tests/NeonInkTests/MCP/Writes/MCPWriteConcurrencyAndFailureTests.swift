import Darwin
import Foundation
@testable import NeonInkCore
import os
import XCTest

final class MCPWriteConcurrencyAndFailureTests: XCTestCase {
    private enum SimulatedError: Error, Equatable {
        case grantRevoked
        case grantDowngradedToReadOnly
        case powerLossDuringTempWrite
        case crashBeforeRename
    }

    private var tempRoot: URL!
    private var libraryRoot: URL!
    private var alternateRoot: URL!
    private var stateURL: URL!
    private var library: LibraryRecord!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = try makeAutoCleaningTempDirectory(prefix: "NeonInkMCPWriteConcurrency")
        tempRoot = base

        libraryRoot = base.appendingPathComponent("Library", isDirectory: true)
        alternateRoot = base.appendingPathComponent("AlternateLibrary", isDirectory: true)
        let stateDir = base.appendingPathComponent("AppState", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: alternateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        stateURL = stateDir.appendingPathComponent("state.json", isDirectory: false)
        library = LibraryRecord(
            displayName: "SharedRepo",
            rootPath: libraryRoot.path
        )
    }

    private static func firstHeadingRange(in data: Data, heading: String) -> Range<Int> {
        let needle = Data(heading.utf8)
        guard let startRange = data.range(of: needle) else {
            return 0..<0
        }
        let afterHeadingStart = startRange.upperBound
        let nextHeading = Data("\n## ".utf8)
        if let nextRange = data.range(of: nextHeading, in: afterHeadingStart..<data.endIndex) {
            return startRange.lowerBound..<(nextRange.lowerBound + 1)
        }
        return startRange.lowerBound..<data.endIndex
    }

    // MARK: - Stale Revisions & Pre-Commit Revalidation

    func testStaleRevisionAtEntryReturnsTypedConflictAndPreservesNewerFile() throws {
        let lib = library!
        let v1 = "# Plan\n\n## Steps\nOld.\n"
        let v2 = "# Plan\n\n## Steps\nHuman edited this.\n"
        let v1Rev = DocumentRevisionHasher.sha256Hex(data: Data(v1.utf8))
        let fileURL = try writeUTF8(v2, to: "plan.md", in: libraryRoot)
        let v2Rev = DocumentRevisionHasher.sha256Hex(data: Data(v2.utf8))

        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "plan.md",
                expectedRevision: v1Rev,
                content: "## Steps\nAgent stale edit.\n",
                sectionID: "## Steps",
                preview: false,
                stateURL: stateURL,
                resolveSection: { data, id in Self.firstHeadingRange(in: data, heading: id) },
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.libraryID, lib.id)
            XCTAssertEqual(conflict.path, "plan.md")
            XCTAssertEqual(conflict.reason, .revisionMismatch)
            XCTAssertEqual(conflict.expectedRevision, v1Rev)
            XCTAssertEqual(conflict.currentRevision, v2Rev)
        }

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), v2)
    }

    func testExternalEditBeforeCommitDetectedByPreCommitRevalidation() throws {
        let lib = library!
        let initial = "# Plan\n\n## Rollback\nInitial rollback.\n"
        let externalEdit = "# Plan\n\n## Rollback\nHuman saved while agent prepared write.\n"
        let fileURL = try writeUTF8(initial, to: "plan.md", in: libraryRoot)
        let initialRev = DocumentRevisionHasher.sha256Hex(data: Data(initial.utf8))
        let externalRev = DocumentRevisionHasher.sha256Hex(data: Data(externalEdit.utf8))

        let hooks = MCPWriteHooks(
            beforeCommitReauthorize: {
                // Simulate an uncoordinated external editor saving right before commit.
                try Data(externalEdit.utf8).write(to: fileURL, options: .atomic)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "plan.md",
                expectedRevision: initialRev,
                content: "## Rollback\nAgent replacement.\n",
                sectionID: "## Rollback",
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { data, id in Self.firstHeadingRange(in: data, heading: id) },
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .changedBeforeCommit)
            XCTAssertEqual(conflict.expectedRevision, initialRev)
            XCTAssertEqual(conflict.currentRevision, externalRev)
        }

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), externalEdit)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["plan.md"])
    }

    func testExternalEditDuringStagingCaughtAfterFsyncAndCleansTempFile() throws {
        let lib = library!
        let initial = "# Plan\n\n## Rollback\nInitial rollback.\n"
        let externalDuringStaging = "# Plan\n\n## Rollback\nHuman saved while temp file was being staged.\n"
        let fileURL = try writeUTF8(initial, to: "plan.md", in: libraryRoot)
        let initialRev = DocumentRevisionHasher.sha256Hex(data: Data(initial.utf8))
        let externalRev = DocumentRevisionHasher.sha256Hex(data: Data(externalDuringStaging.utf8))
        let observedTempFile = OSAllocatedUnfairLock(initialState: false)
        let rootURL = libraryRoot!

        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: {
                // Verify temp staging file is actually on disk when the external edit arrives.
                let entries = try FileManager.default.subpathsOfDirectory(atPath: rootURL.path)
                if entries.contains(where: { $0.hasPrefix(".neonink-tmp-") }) {
                    observedTempFile.withLock { $0 = true }
                }
                // External writer mutates target file during slow staging before fsync/close.
                try Data(externalDuringStaging.utf8).write(to: fileURL, options: .atomic)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "plan.md",
                expectedRevision: initialRev,
                content: "## Rollback\nAgent stale write.\n",
                sectionID: "## Rollback",
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { data, id in Self.firstHeadingRange(in: data, heading: id) },
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .changedBeforeCommit)
            XCTAssertEqual(conflict.expectedRevision, initialRev)
            XCTAssertEqual(conflict.currentRevision, externalRev)
        }

        XCTAssertTrue(observedTempFile.withLock { $0 }, "Expected staging file to exist during hook")
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), externalDuringStaging)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["plan.md"])
    }

    func testExternalCreateDuringStagingCaughtBeforeRenameAndCleansTempFile() throws {
        let lib = library!
        let externalHTML = "<html><body>Created while agent staged</body></html>\n"
        let externalRev = DocumentRevisionHasher.sha256Hex(data: Data(externalHTML.utf8))
        let targetURL = libraryRoot.appendingPathComponent("reports/bench.html")

        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: {
                try Data(externalHTML.utf8).write(to: targetURL, options: .atomic)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "reports/bench.html",
                expectedRevision: nil,
                content: "<html><body>Agent create</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .alreadyExists)
            XCTAssertNil(conflict.expectedRevision)
            XCTAssertEqual(conflict.currentRevision, externalRev)
        }

        XCTAssertEqual(try String(contentsOf: targetURL, encoding: .utf8), externalHTML)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["reports", "reports/bench.html"])
    }

    func testGrantRevokedDuringStagingAbortsAfterCloseAndCleansTempFile() throws {
        let lib = library!
        let original = "<html><body>Original Report</body></html>\n"
        let fileURL = try writeUTF8(original, to: "reports/status.html", in: libraryRoot)
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))
        let revoked = OSAllocatedUnfairLock(initialState: false)
        let authEvents = OSAllocatedUnfairLock<[String]>(initialState: [])

        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: {
                authEvents.withLock { $0.append("staged") }
                // Grant revoked while temp file is being written/fsynced.
                revoked.withLock { $0 = true }
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "reports/status.html",
                expectedRevision: rev,
                content: "<html><body>Unauthorized Update</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: {
                    let isRevoked = revoked.withLock { $0 }
                    authEvents.withLock { $0.append(isRevoked ? "reauth_revoked" : "reauth_ok") }
                    if isRevoked {
                        throw SimulatedError.grantRevoked
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .grantRevoked)
        }

        // Proves both post-lock reauth and final post-staging reauth ran, with final reauth aborting before rename.
        XCTAssertEqual(authEvents.withLock { $0 }, ["reauth_ok", "reauth_ok", "staged", "reauth_revoked"])
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["reports", "reports/status.html"])
    }

    func testParentDirectorySwappedDuringEditStagingAbortsPreservesUserFileAndCleansOriginalTemp() throws {
        let lib = library!
        let original = "<html><body>Original In Moved Dir</body></html>\n"
        let userFileInSwappedDir = "<html><body>Fresh User File In Replacement Dir</body></html>\n"
        let originalFile = try writeUTF8(original, to: "docs/report.html", in: libraryRoot)
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))

        let docsDir = libraryRoot.appendingPathComponent("docs", isDirectory: true)
        let movedDocsDir = libraryRoot.appendingPathComponent("docs-moved", isDirectory: true)

        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: {
                // Move original parent away and replace with a brand new directory containing a user file
                // (even with identical bytes, parent identity check must still catch the directory swap!).
                try FileManager.default.moveItem(at: docsDir, to: movedDocsDir)
                try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
                try Data(userFileInSwappedDir.utf8).write(
                    to: docsDir.appendingPathComponent("report.html"),
                    options: .atomic
                )
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "docs/report.html",
                expectedRevision: rev,
                content: "<html><body>Stale Agent Write</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "parent_identity", errno: ESTALE))
        }

        // Both the moved original file and the new user file in the swapped dir are preserved,
        // and the staged temp file inside docs-moved was safely unlinked via the pinned staging FD!
        XCTAssertEqual(
            try String(contentsOf: movedDocsDir.appendingPathComponent("report.html"), encoding: .utf8),
            original
        )
        XCTAssertEqual(try String(contentsOf: originalFile, encoding: .utf8), userFileInSwappedDir)
        XCTAssertEqual(
            try allEntries(in: libraryRoot),
            ["docs", "docs-moved", "docs-moved/report.html", "docs/report.html"]
        )
    }

    func testParentDirectorySwappedToSymlinkDuringStagingAbortsWithoutTouchingExternalTarget() throws {
        let lib = library!
        let original = "<html><body>Original</body></html>\n"
        let externalFile = try writeUTF8("<html><body>Outside Secret</body></html>\n", to: "report.html", in: alternateRoot)
        _ = try writeUTF8(original, to: "docs/report.html", in: libraryRoot)
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))

        let docsDir = libraryRoot.appendingPathComponent("docs", isDirectory: true)
        let movedDocsDir = libraryRoot.appendingPathComponent("docs-moved", isDirectory: true)
        let altRoot = alternateRoot!

        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: {
                try FileManager.default.moveItem(at: docsDir, to: movedDocsDir)
                try FileManager.default.createSymbolicLink(at: docsDir, withDestinationURL: altRoot)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "docs/report.html",
                expectedRevision: rev,
                content: "<html><body>Injected</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .symlinkNotAllowed(path: "docs/report.html"))
        }

        XCTAssertEqual(try String(contentsOf: externalFile, encoding: .utf8), "<html><body>Outside Secret</body></html>\n")
        XCTAssertEqual(
            try allEntries(in: movedDocsDir),
            ["report.html"]
        )
    }

    func testParentDirectorySwappedDuringCreateStagingDoesNotRemoveSwappedEmptyDirectories() throws {
        let lib = library!
        let createdTopDir = libraryRoot.appendingPathComponent("fresh", isDirectory: true)
        let movedTopDir = libraryRoot.appendingPathComponent("fresh-moved", isDirectory: true)
        let swappedNestedDir = createdTopDir.appendingPathComponent("nested", isDirectory: true)

        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: {
                // Swap newly created `fresh` directory with a brand-new empty `fresh/nested` directory tree.
                // Unsafe path-based rmdir cleanup would mistakenly delete the user's swapped empty directories!
                try FileManager.default.moveItem(at: createdTopDir, to: movedTopDir)
                try FileManager.default.createDirectory(at: swappedNestedDir, withIntermediateDirectories: true)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "fresh/nested/plan.md",
                expectedRevision: nil,
                content: "# Created\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "parent_identity", errno: ESTALE))
        }

        // Swapped empty directories MUST remain intact (no unsafe rmdir), AND staged temp file in fresh-moved/nested MUST be cleaned!
        XCTAssertTrue(FileManager.default.fileExists(atPath: swappedNestedDir.path))
        XCTAssertEqual(try allEntries(in: movedTopDir), ["nested"])
        XCTAssertEqual(try allEntries(in: createdTopDir), ["nested"])
    }

    func testConcurrentExternalCreateBeforeAtomicRenameNeverClobbers() throws {
        let lib = library!
        let externalHTML = "<html><body>External winner</body></html>\n"
        let externalRev = DocumentRevisionHasher.sha256Hex(data: Data(externalHTML.utf8))
        let targetURL = libraryRoot.appendingPathComponent("reports/new.html")

        let hooks = MCPWriteHooks(
            beforeAtomicRename: {
                // Simulate an uncoordinated external process creating target right before renameatx_np(RENAME_EXCL).
                try Data(externalHTML.utf8).write(to: targetURL, options: .atomic)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "reports/new.html",
                expectedRevision: nil,
                content: "<html><body>Agent loser</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .alreadyExists)
            XCTAssertNil(conflict.expectedRevision)
            XCTAssertEqual(conflict.currentRevision, externalRev)
        }

        XCTAssertEqual(try String(contentsOf: targetURL, encoding: .utf8), externalHTML)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["reports", "reports/new.html"])
    }

    // MARK: - Revoked Grants, Mid-Flight Exclusions, & Root Identity Swaps

    func testRevokedGrantBeforeEntryNeverTouchesFilesystemOrLeaksExistence() throws {
        var lib = library!
        lib.exclusions.append("secret-custom-folder")
        let entriesBefore = try allEntries(in: tempRoot)
        // Note: file does not exist; revoked auth must fail BEFORE reporting fileNotFound!
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "nonexistent.html",
                expectedRevision: String(repeating: "0", count: 64),
                content: "<html></html>",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { throw SimulatedError.grantRevoked }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .grantRevoked)
        }

        // Revoked auth must also fail BEFORE leaking library-specific custom exclusion rules!
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "secret-custom-folder/note.md",
                expectedRevision: nil,
                content: "# Probe\n",
                sectionID: nil,
                preview: true,
                stateURL: stateURL,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { throw SimulatedError.grantRevoked }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .grantRevoked)
        }

        // Preview also requires active authorization
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "new.md",
                expectedRevision: nil,
                content: "# Hi\n",
                sectionID: nil,
                preview: true,
                stateURL: stateURL,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { throw SimulatedError.grantDowngradedToReadOnly }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .grantDowngradedToReadOnly)
        }

        // A missing library folder must not be reported before authorization either.
        let absentLibrary = LibraryRecord(displayName: "Absent", rootPath: tempRoot.appendingPathComponent("Absent").path)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: absentLibrary,
                path: "new.md",
                expectedRevision: nil,
                content: "# Hi\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { throw SimulatedError.grantRevoked }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .grantRevoked)
        }

        // Nothing was created anywhere, including lock files beside the app state.
        XCTAssertEqual(try allEntries(in: tempRoot), entriesBefore)
    }

    func testCaseInsensitiveExclusionBypassBlockedOnCaseInsensitiveVolume() throws {
        let lib = library!
        let rootFD = Darwin.open(libraryRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(rootFD, 0)
        defer { if rootFD >= 0 { _ = Darwin.close(rootFD) } }
        let caseSensitive = Darwin.fpathconf(rootFD, _PC_CASE_SENSITIVE)
        XCTAssertGreaterThanOrEqual(caseSensitive, 0, "Could not determine volume case sensitivity.")
        try XCTSkipIf(caseSensitive > 0, "Requires a case-insensitive volume.")

        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "BUILD/report.html",
                expectedRevision: nil,
                content: "<html></html>",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: "BUILD/report.html"))
        }
    }

    func testConcurrentSymlinkAppearingBeforeCreateRenameRejectedWithoutFollowing() throws {
        let lib = library!
        let externalTarget = alternateRoot.appendingPathComponent("should-stay-untouched.html")
        let targetLink = libraryRoot.appendingPathComponent("raced.html")

        let hooks = MCPWriteHooks(
            beforeAtomicRename: {
                try FileManager.default.createSymbolicLink(at: targetLink, withDestinationURL: externalTarget)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "raced.html",
                expectedRevision: nil,
                content: "<html><body>Should Not Follow</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .symlinkNotAllowed(path: "raced.html"))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: externalTarget.path))
        XCTAssertEqual(try allEntries(in: libraryRoot), ["raced.html"])
    }

    func testExclusionsUpdatedBeforeCommitBlocksWrite() throws {
        let lib = library!
        let original = "<html><body>v1</body></html>\n"
        let fileURL = try writeUTF8(original, to: "drafts/report.html", in: libraryRoot)
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))
        let callCount = OSAllocatedUnfairLock(initialState: 0)

        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "drafts/report.html",
                expectedRevision: rev,
                content: "<html><body>v2</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: {
                    let count = callCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if count >= 2 {
                        var updated = lib
                        updated.exclusions.append("drafts")
                        return updated
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: "drafts/report.html"))
        }

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), original)
    }

    func testExclusionAddedAfterStagingBlocksCreateAndRemovesStagedFile() throws {
        let lib = library!
        let excluded = OSAllocatedUnfairLock(initialState: false)
        let staged = OSAllocatedUnfairLock(initialState: false)

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "drafts/new.html",
                expectedRevision: nil,
                content: "<html><body>New</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(
                    beforeCommitReauthorize: { excluded.withLock { $0 = true } },
                    afterTempFileWriteBeforeSync: { staged.withLock { $0 = true } }
                ),
                resolveSection: { _, _ in 0..<0 },
                reauthorize: {
                    guard excluded.withLock({ $0 }) else { return lib }
                    var updated = lib
                    updated.exclusions.append("drafts")
                    return updated
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: "drafts/new.html"))
        }

        XCTAssertTrue(staged.withLock { $0 }, "The exclusion must arrive after the file was staged.")
        XCTAssertEqual(try allEntries(in: libraryRoot), [])
    }

    func testRootIdentitySwappedBeforeCommitAbortsWithoutMutatingEitherDirectory() throws {
        // Set up a symlinked library root that gets retargeted mid-write to alternateRoot!
        let symlinkRoot = tempRoot.appendingPathComponent("MutableRootLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: libraryRoot)

        let linkedLib = LibraryRecord(
            displayName: "LinkedLib",
            rootPath: symlinkRoot.path
        )

        let original = "<html><body>Original Root</body></html>\n"
        let altOriginal = "<html><body>Alternate Root</body></html>\n"
        let origFile = try writeUTF8(original, to: "report.html", in: libraryRoot)
        let altFile = try writeUTF8(altOriginal, to: "report.html", in: alternateRoot)
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))

        let altRoot = alternateRoot!
        let hooks = MCPWriteHooks(
            beforeCommitReauthorize: {
                try FileManager.default.removeItem(at: symlinkRoot)
                try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: altRoot)
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: linkedLib,
                path: "report.html",
                expectedRevision: rev,
                content: "<html><body>Injected</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { linkedLib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: linkedLib.id))
        }

        XCTAssertEqual(try String(contentsOf: origFile, encoding: .utf8), original)
        XCTAssertEqual(try String(contentsOf: altFile, encoding: .utf8), altOriginal)
    }

    func testGrantRevokedAfterLockAcquiredSkipsCreateDirectoriesAndStaging() throws {
        let lib = library!
        let revoked = OSAllocatedUnfairLock(initialState: false)
        let staged = OSAllocatedUnfairLock(initialState: false)
        let authEvents = OSAllocatedUnfairLock<[String]>(initialState: [])

        // 1. Create-mode write with nested missing directories: revoking after lock acquisition
        // must abort before prepareWrite, mkdirat, or temp file staging.
        let createHooks = MCPWriteHooks(
            afterLockAcquired: {
                authEvents.withLock { $0.append("after_lock") }
                revoked.withLock { $0 = true }
            },
            afterTempFileWriteBeforeSync: {
                staged.withLock { $0 = true }
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "newdir/sub/plan.md",
                expectedRevision: nil,
                content: "# Should Never Be Staged\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: createHooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: {
                    let isRevoked = revoked.withLock { $0 }
                    authEvents.withLock { $0.append(isRevoked ? "reauth_revoked" : "reauth_ok") }
                    if isRevoked {
                        throw SimulatedError.grantRevoked
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .grantRevoked)
        }

        XCTAssertFalse(staged.withLock { $0 }, "Temp file staging must never be reached after post-lock revocation")
        XCTAssertEqual(authEvents.withLock { $0 }, ["reauth_ok", "after_lock", "reauth_revoked"])
        XCTAssertEqual(try allEntries(in: libraryRoot), [])

        // 2. Edit-mode write downgraded to read-only after lock acquisition must abort before
        // prepareWrite (never calling resolveSection) and before temp file staging.
        let original = "# Plan\n\n## Steps\nKeep untouched.\n"
        let editURL = try writeUTF8(original, to: "plan.md", in: libraryRoot)
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))
        let downgraded = OSAllocatedUnfairLock(initialState: false)
        let resolvedSection = OSAllocatedUnfairLock(initialState: false)
        let editStaged = OSAllocatedUnfairLock(initialState: false)

        let editHooks = MCPWriteHooks(
            afterLockAcquired: {
                downgraded.withLock { $0 = true }
            },
            afterTempFileWriteBeforeSync: {
                editStaged.withLock { $0 = true }
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "plan.md",
                expectedRevision: rev,
                content: "## Steps\nUnauthorized edit.\n",
                sectionID: "## Steps",
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: editHooks,
                resolveSection: { data, id in
                    resolvedSection.withLock { $0 = true }
                    return Self.firstHeadingRange(in: data, heading: id)
                },
                reauthorize: {
                    if downgraded.withLock({ $0 }) {
                        throw SimulatedError.grantDowngradedToReadOnly
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .grantDowngradedToReadOnly)
        }

        XCTAssertFalse(resolvedSection.withLock { $0 }, "prepareWrite/resolveSection must not run after post-lock downgrade")
        XCTAssertFalse(editStaged.withLock { $0 }, "Temp file staging must not run after post-lock downgrade")
        XCTAssertEqual(try String(contentsOf: editURL, encoding: .utf8), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["plan.md"])
    }

    func testExclusionAddedAfterLockAcquiredSkipsCreateDirectoriesAndStaging() throws {
        let lib = library!
        let excludedAfterLock = OSAllocatedUnfairLock(initialState: false)
        let staged = OSAllocatedUnfairLock(initialState: false)

        let hooks = MCPWriteHooks(
            afterLockAcquired: {
                excludedAfterLock.withLock { $0 = true }
            },
            afterTempFileWriteBeforeSync: {
                staged.withLock { $0 = true }
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "newdir/sub/plan.md",
                expectedRevision: nil,
                content: "# Excluded Under Lock\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: hooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: {
                    if excludedAfterLock.withLock({ $0 }) {
                        var updated = lib
                        updated.exclusions.append("newdir")
                        return updated
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: "newdir/sub/plan.md"))
        }

        XCTAssertFalse(staged.withLock { $0 }, "Temp file staging must never be reached when exclusion is added under lock")
        XCTAssertEqual(try allEntries(in: libraryRoot), [])
    }

    func testRootReconnectedOrSwappedAfterLockAcquiredSkipsCreateDirectoriesAndLeaksNothing() throws {
        let lib = library!
        let altRoot = alternateRoot!

        // 1. Library reconnected in app state to alternateRoot while waiting for lock.
        let reconnected = OSAllocatedUnfairLock(initialState: false)
        let reconnectStaged = OSAllocatedUnfairLock(initialState: false)

        let reconnectHooks = MCPWriteHooks(
            afterLockAcquired: {
                reconnected.withLock { $0 = true }
            },
            afterTempFileWriteBeforeSync: {
                reconnectStaged.withLock { $0 = true }
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "newdir/sub/plan.md",
                expectedRevision: nil,
                content: "# Should Not Leak Dirs\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: reconnectHooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: {
                    if reconnected.withLock({ $0 }) {
                        return LibraryRecord(
                            id: lib.id,
                            displayName: lib.displayName,
                            rootPath: altRoot.path
                        )
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: lib.id))
        }

        XCTAssertFalse(reconnectStaged.withLock { $0 })
        XCTAssertEqual(try allEntries(in: libraryRoot), [])
        XCTAssertEqual(try allEntries(in: alternateRoot), [])

        // 2. Symlinked library root retargeted on disk to alternateRoot while waiting for lock.
        let symlinkRoot = tempRoot.appendingPathComponent("MutableCreateRootLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: libraryRoot)

        let linkedLib = LibraryRecord(
            displayName: "LinkedCreateLib",
            rootPath: symlinkRoot.path
        )
        let swapStaged = OSAllocatedUnfairLock(initialState: false)

        let swapHooks = MCPWriteHooks(
            afterLockAcquired: {
                try FileManager.default.removeItem(at: symlinkRoot)
                try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: altRoot)
            },
            afterTempFileWriteBeforeSync: {
                swapStaged.withLock { $0 = true }
            }
        )

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: linkedLib,
                path: "newdir/sub/plan.md",
                expectedRevision: nil,
                content: "# Should Not Leak Dirs\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: swapHooks,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { linkedLib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: linkedLib.id))
        }

        XCTAssertFalse(swapStaged.withLock { $0 })
        XCTAssertEqual(try allEntries(in: libraryRoot), [])
        XCTAssertEqual(try allEntries(in: alternateRoot), [])
    }

    func testContendingWriterBlockedOnLockRespectsLiveRevocationExclusionAndRootReconnectWithoutLibraryMutation() throws {
        enum LockWaitMutation: Sendable {
            case revokeAccess
            case addExclusion
            case reconnectRoot
        }

        let lib = library!
        let altRoot = alternateRoot!
        let state = stateURL!
        let rootIdentity = try XCTUnwrap(LibraryFileSystem.filesystemIdentity(of: libraryRoot))
        let targetPath = "newdir/sub/plan.md"

        let scenarios: [LockWaitMutation] = [.revokeAccess, .addExclusion, .reconnectRoot]
        for scenario in scenarios {
            // Writer A holds the real DocumentWriteFileLock for targetPath.
            let heldLock = try DocumentWriteFileLock.acquire(
                rootIdentity: rootIdentity,
                relativePath: targetPath,
                stateURL: state,
                timeoutSeconds: 5.0
            )
            var lockReleased = false
            defer {
                if !lockReleased {
                    heldLock.release()
                }
            }

            let writerBDone = DispatchGroup()
            let mutated = OSAllocatedUnfairLock(initialState: false)
            let events = OSAllocatedUnfairLock(initialState: [String]())
            let staged = OSAllocatedUnfairLock(initialState: false)
            let outcome = OSAllocatedUnfairLock<Result<MCPWriteResult, Error>?>(initialState: nil)

            writerBDone.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let result: Result<MCPWriteResult, Error>
                do {
                    let writeResult = try MCPWriteService.applyInternal(
                        library: lib,
                        path: targetPath,
                        expectedRevision: nil,
                        content: "# Blocked Writer B\n",
                        sectionID: nil,
                        preview: false,
                        stateURL: state,
                        limits: MCPWriteLimits(lockTimeoutSeconds: 5.0),
                        hooks: MCPWriteHooks(
                            afterLockAcquired: {
                                events.withLock { $0.append("locked") }
                            },
                            afterTempFileWriteBeforeSync: {
                                staged.withLock { $0 = true }
                            }
                        ),
                        resolveSection: { _, _ in 0..<0 },
                        reauthorize: {
                            events.withLock { $0.append("authorized") }
                            if mutated.withLock({ $0 }) {
                                switch scenario {
                                case .revokeAccess:
                                    throw SimulatedError.grantRevoked
                                case .addExclusion:
                                    var updated = lib
                                    updated.exclusions.append("newdir")
                                    return updated
                                case .reconnectRoot:
                                    return LibraryRecord(
                                        id: lib.id,
                                        displayName: lib.displayName,
                                        rootPath: altRoot.path
                                    )
                                }
                            }
                            return lib
                        }
                    )
                    result = .success(writeResult)
                } catch {
                    result = .failure(error)
                }
                outcome.withLock { $0 = result }
                writerBDone.leave()
            }

            // Writer B takes the shared library lock just before it asks for the document lock held here,
            // so an exclusive library lock becomes unavailable once Writer B reaches that point.
            var writerBIsWaiting = false
            let deadline = Date().addingTimeInterval(4)
            while !writerBIsWaiting, Date() < deadline {
                do {
                    let probe = try LibraryMutationLock.acquire(root: rootIdentity, stateURL: state, exclusive: true, timeout: 0)
                    Darwin.close(probe)
                    Thread.sleep(forTimeInterval: 0.001)
                } catch MCPWriteError.lockTimeout {
                    writerBIsWaiting = true
                }
            }
            XCTAssertTrue(writerBIsWaiting, "Writer B must reach the locks for scenario \(scenario)")
            XCTAssertEqual(events.withLock { $0 }, ["authorized"])

            // Apply state mutation while Writer A still holds the lock, then release Writer A's lock.
            mutated.withLock { $0 = true }
            heldLock.release()
            lockReleased = true

            XCTAssertEqual(writerBDone.wait(timeout: .now() + 5.0), .success)

            let captured = try XCTUnwrap(outcome.withLock { $0 })
            switch captured {
            case .success(let res):
                XCTFail("Expected Writer B to abort for scenario \(scenario), got \(res)")
            case .failure(let error):
                switch scenario {
                case .revokeAccess:
                    XCTAssertEqual(error as? SimulatedError, .grantRevoked)
                case .addExclusion:
                    XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: targetPath))
                case .reconnectRoot:
                    XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: lib.id))
                }
            }

            // Writer B must have reauthorized only after taking the lock, never reached staging,
            // and created zero directories or temp files in either folder.
            XCTAssertEqual(events.withLock { $0 }, ["authorized", "locked", "authorized"])
            XCTAssertFalse(staged.withLock { $0 })
            XCTAssertEqual(try allEntries(in: libraryRoot), [])
            XCTAssertEqual(try allEntries(in: alternateRoot), [])
        }
    }

    // MARK: - Interrupted Writes & Temporary Cleanup

    func testInterruptedEditCleansTempFilePreservesOriginalAndReleasesLock() throws {
        let lib = library!
        let original = "<html><body>Original Safe Bytes</body></html>\n"
        let fileURL = try writeUTF8(original, to: "report.html", in: libraryRoot)
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))

        // 1. Interruption after writing bytes to temp file, before fsync/rename
        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "report.html",
                expectedRevision: rev,
                content: "<html><body>Interrupted Write</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    throw SimulatedError.powerLossDuringTempWrite
                }),
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .powerLossDuringTempWrite)
        }

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["report.html"])

        // 2. Interruption right before atomic rename (after fsync & close)
        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "report.html",
                expectedRevision: rev,
                content: "<html><body>Interrupted Before Rename</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(beforeAtomicRename: {
                    throw SimulatedError.crashBeforeRename
                }),
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .crashBeforeRename)
        }

        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["report.html"])

        // 3. Subsequent write succeeds immediately (proving lock was cleanly released)
        let recovery = try MCPWriteService.apply(
            library: lib,
            path: "report.html",
            expectedRevision: rev,
            content: "<html><body>Recovered Write</body></html>\n",
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            resolveSection: { _, _ in 0..<0 },
            reauthorize: { lib }
        )
        XCTAssertTrue(recovery.applied)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "<html><body>Recovered Write</body></html>\n")
        XCTAssertEqual(try allEntries(in: libraryRoot), ["report.html"])
    }

    func testInterruptedCreateCleansTempFileAndNewlyCreatedEmptyDirectories() throws {
        let lib = library!

        XCTAssertThrowsError(
            try MCPWriteService.applyInternal(
                library: lib,
                path: "nested/deep/new-plan.md",
                expectedRevision: nil,
                content: "# Partial\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    throw SimulatedError.powerLossDuringTempWrite
                }),
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .powerLossDuringTempWrite)
        }

        XCTAssertEqual(try allEntries(in: libraryRoot), [])
    }

    // MARK: - Concurrent Writers (In-Process & Cross-Process)

    func testConcurrentWritersRacingSameRevisionSerializeCleanlyWithOneWinnerAndOneConflict() throws {
        let lib = library!
        let initial = "# Spec\n\n## Status\nDraft.\n\n## Footer\nKeep.\n"
        let fileURL = try writeUTF8(initial, to: "spec.md", in: libraryRoot)
        let initialRev = DocumentRevisionHasher.sha256Hex(data: Data(initial.utf8))
        let state = stateURL!

        let writerCount = 6
        let startGate = DispatchSemaphore(value: 0)
        let readyGroup = DispatchGroup()
        let doneGroup = DispatchGroup()
        let outcomes = OSAllocatedUnfairLock<[Result<MCPWriteResult, Error>]>(initialState: [])

        for index in 0..<writerCount {
            readyGroup.enter()
            doneGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                readyGroup.leave()
                startGate.wait()
                let result: Result<MCPWriteResult, Error>
                do {
                    let writeResult = try MCPWriteService.apply(
                        library: lib,
                        path: "spec.md",
                        expectedRevision: initialRev,
                        content: "## Status\nUpdated by writer \(index).\n\n",
                        sectionID: "## Status",
                        preview: false,
                        stateURL: state,
                        resolveSection: { data, id in Self.firstHeadingRange(in: data, heading: id) },
                        reauthorize: { lib }
                    )
                    result = .success(writeResult)
                } catch {
                    result = .failure(error)
                }
                outcomes.withLock { $0.append(result) }
                doneGroup.leave()
            }
        }

        readyGroup.wait()
        for _ in 0..<writerCount {
            startGate.signal()
        }
        doneGroup.wait()

        let collected = outcomes.withLock { $0 }
        XCTAssertEqual(collected.count, writerCount)

        var winners: [MCPWriteResult] = []
        var conflicts: [MCPWriteConflict] = []
        for outcome in collected {
            switch outcome {
            case .success(let res):
                winners.append(res)
            case .failure(let err):
                guard case MCPWriteError.conflict(let conflict) = err else {
                    return XCTFail("Unexpected non-conflict error: \(err)")
                }
                conflicts.append(conflict)
            }
        }

        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(conflicts.count, writerCount - 1)

        let winner = try XCTUnwrap(winners.first)
        let finalBytes = try Data(contentsOf: fileURL)
        let finalRev = DocumentRevisionHasher.sha256Hex(data: finalBytes)
        XCTAssertEqual(winner.revision, finalRev)

        for conflict in conflicts {
            XCTAssertEqual(conflict.reason, .revisionMismatch)
            XCTAssertEqual(conflict.expectedRevision, initialRev)
            XCTAssertEqual(conflict.currentRevision, finalRev)
        }

        let finalText = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(finalText.hasSuffix("## Footer\nKeep.\n"))
        XCTAssertEqual(try allEntries(in: libraryRoot), ["spec.md"])
    }

    func testEquivalentUnicodePathsUseTheSameWriteLock() throws {
        let root = try XCTUnwrap(LibraryFileSystem.filesystemIdentity(of: libraryRoot))
        let directory = try DocumentWriteLockDirectory.ensureLockDirectory(stateURL: stateURL)
        func lockURL(_ path: String) -> URL {
            DocumentWriteLockDirectory.lockFileURL(rootIdentity: root, relativePath: path, in: directory)
        }
        XCTAssertEqual(lockURL("Plans/Café.md"), lockURL("plans/cafe\u{301}.md"))
        XCTAssertNotEqual(lockURL("Plans/Café.md"), lockURL("plans/cafe.md"))
    }

    func testCrossProcessFlockSerializesAndRespectsLockTimeout() throws {
        let lib = library!
        let initial = "<html><body>v1</body></html>\n"
        let fileURL = try writeUTF8(initial, to: "cross-proc.html", in: libraryRoot)
        let initialRev = DocumentRevisionHasher.sha256Hex(data: Data(initial.utf8))

        // Compute the exact outside-library lock file path for this document.
        let rootIdentity = try XCTUnwrap(LibraryFileSystem.filesystemIdentity(of: libraryRoot))
        let lockDir = try DocumentWriteLockDirectory.ensureLockDirectory(stateURL: stateURL)
        let lockFile = DocumentWriteLockDirectory.lockFileURL(
            rootIdentity: rootIdentity,
            relativePath: "cross-proc.html",
            in: lockDir
        )

        // Launch a real separate OS process holding an exclusive BSD flock on the lock file.
        let readyPipe = Pipe()
        let releasePipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [
            "-c",
            """
            import fcntl, os, sys
            fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            sys.stdout.write("LOCKED\\n")
            sys.stdout.flush()
            sys.stdin.read(1)
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
            """,
            lockFile.path
        ]
        process.standardOutput = readyPipe
        process.standardInput = releasePipe
        try process.run()
        defer {
            try? releasePipe.fileHandleForWriting.close()
            if process.isRunning {
                process.terminate()
            }
            process.waitUntilExit()
        }

        // Wait until child process confirms it holds flock(LOCK_EX).
        let lockedBanner = readyPipe.fileHandleForReading.readData(ofLength: 7)
        XCTAssertEqual(String(decoding: lockedBanner, as: UTF8.self), "LOCKED\n")

        // 1. Short lock timeout must fail with .lockTimeout without modifying the file.
        let shortLimits = MCPWriteLimits(lockTimeoutSeconds: 0.15)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "cross-proc.html",
                expectedRevision: initialRev,
                content: "<html><body>Should Timeout</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                limits: shortLimits,
                resolveSection: { _, _ in 0..<0 },
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .lockTimeout(path: "cross-proc.html"))
        }
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), initial)

        // 2. Schedule child process to release lock after 120ms; writer waits and then commits cleanly!
        let start = ContinuousClock.now
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
            try? releasePipe.fileHandleForWriting.write(contentsOf: Data("x".utf8))
            try? releasePipe.fileHandleForWriting.close()
        }

        let committed = try MCPWriteService.apply(
            library: lib,
            path: "cross-proc.html",
            expectedRevision: initialRev,
            content: "<html><body>Committed After Unlock</body></html>\n",
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            limits: MCPWriteLimits(lockTimeoutSeconds: 5.0),
            resolveSection: { _, _ in 0..<0 },
            reauthorize: { lib }
        )
        let elapsed = start.duration(to: .now)

        XCTAssertTrue(committed.applied)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(80), "Writer must wait until cooperating process releases flock")
        XCTAssertEqual(
            try String(contentsOf: fileURL, encoding: .utf8),
            "<html><body>Committed After Unlock</body></html>\n"
        )
    }
}
