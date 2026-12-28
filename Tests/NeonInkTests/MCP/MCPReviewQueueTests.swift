import Darwin
import Foundation
@testable import NeonInkCore
@testable import NeonInkMCP
import os
import Synchronization
import XCTest

final class MCPReviewQueueTests: XCTestCase {
    // MARK: - Helpers

    private func overwriteInPlace(_ text: String, at url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
    }

    // MARK: - Storage Isolation & Wire Format

    func testQueueStorageDerivedFromStateURLOutsideLibrariesAndDisposableIndex() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueIsolation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("PrivateLibrary", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let html = "<!doctype html><html><body><h1>Bench</h1></body></html>"
        _ = try writeUTF8(html, to: "reports/bench.html", in: libRoot)
        let beforeLib = try snapshotDirectoryInventory(at: libRoot)
        XCTAssertNotNil(beforeLib["reports/bench.html"])

        let persistence = PersistenceStore(fileURL: appSupport.appendingPathComponent("state.json"))
        let searchIndex = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        _ = searchIndex
        XCTAssertTrue(FileManager.default.fileExists(atPath: persistence.searchDatabaseURL.path))

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        let rev = sha256(html)
        let timestamp = Date(timeIntervalSince1970: 1_750_000_000)

        XCTAssertFalse(LibraryFileSystem.pathComponentsContain(root: libRoot, candidate: queue.queueDirectoryURL))
        XCTAssertTrue(
            LibraryFileSystem.pathComponentsContain(
                root: appSupport,
                candidate: queue.queueDirectoryURL
            )
        )

        let isNew = try queue.submit(
            library: library,
            path: "reports/bench.html",
            revision: rev,
            requestedAt: timestamp
        )
        XCTAssertTrue(isNew)

        // Verify library directory stayed completely read-only, including folders and symlinks.
        XCTAssertEqual(try snapshotDirectoryInventory(at: libRoot), beforeLib)

        // Verify snake_case JSON wire format on disk.
        let pendingNames = try FileManager.default.contentsOfDirectory(atPath: queue.pendingDirectoryURL.path)
            .filter { $0.hasSuffix(".json") }
        XCTAssertEqual(pendingNames.count, 1)
        let rawJSON = try Data(
            contentsOf: queue.pendingDirectoryURL.appendingPathComponent(try XCTUnwrap(pendingNames.first))
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: rawJSON) as? [String: Any])
        XCTAssertNotNil(object["request_id"] as? String)
        XCTAssertEqual(object["library_id"] as? String, library.id.uuidString)
        XCTAssertEqual(object["path"] as? String, "reports/bench.html")
        XCTAssertEqual(object["revision"] as? String, rev)
        XCTAssertNotNil(object["requested_at"] as? String)
        XCTAssertNil(object["libraryID"])
        XCTAssertNil(object["requestedAt"])

        // Deleting the disposable SQLite search index must not affect queued requests.
        try SearchIndex.deleteDatabase(at: persistence.searchDatabaseURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: persistence.searchDatabaseURL.path))

        let reloadedQueue = MCPReviewQueue(stateURL: persistence.fileURL)
        let pending = try reloadedQueue.pendingRequests()
        XCTAssertEqual(pending.count, 1)
        let pendingRequest = try XCTUnwrap(pending.first)
        XCTAssertEqual(pendingRequest.libraryID, library.id)
        XCTAssertEqual(pendingRequest.path, "reports/bench.html")
        XCTAssertEqual(pendingRequest.revision, rev)
    }

    // MARK: - Input Validation & No Private Root Leakage

    func testSubmitValidationAndNoPrivateRootLeakageInErrors() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueValidation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let secretRootName = "TopSecretPersonalVault-99182"
        let libRoot = workspace.appendingPathComponent(secretRootName, isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let library = LibraryRecord(
            displayName: "PrivateVault",
            rootPath: libRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["drafts"]
        )
        let queue = MCPReviewQueue(stateURL: stateURL)
        let validRev = sha256("# Hello\n")

        let invalidPaths: [(String, MCPReviewQueueError)] = [
            ("", .invalidRelativePath),
            ("/", .invalidRelativePath),
            ("/etc/passwd.md", .invalidRelativePath),
            ("../escape.md", .invalidRelativePath),
            ("docs/../../escape.md", .invalidRelativePath),
            ("./plan.md", .invalidRelativePath),
            ("docs//plan.md", .invalidRelativePath),
            ("docs/plan.md/", .invalidRelativePath),
            ("docs\\plan.md", .invalidRelativePath),
            ("docs/plan\0.md", .invalidRelativePath),
            (".hidden.md", .excludedPath),
            ("node_modules/readme.md", .excludedPath),
            ("drafts/wip.md", .excludedPath),
            ("notes/data.json", .unsupportedDocumentFormat),
            ("notes/script.swift", .unsupportedDocumentFormat),
            ("notes/plain.txt", .unsupportedDocumentFormat),
            ("README", .unsupportedDocumentFormat)
        ]

        for (badPath, expectedError) in invalidPaths {
            XCTAssertThrowsError(try queue.submit(library: library, path: badPath, revision: validRev)) { error in
                XCTAssertEqual(error as? MCPReviewQueueError, expectedError, "Path '\(badPath)'")
                let description = error.localizedDescription
                XCTAssertFalse(description.contains(secretRootName), "Error leaked root name: \(description)")
                XCTAssertFalse(description.contains(stateURL.path), "Error leaked state path: \(description)")
            }
        }

        let invalidRevisions = [
            "",
            "abc123",
            validRev.uppercased(),
            String(repeating: "g", count: 64),
            validRev + "0"
        ]

        for badRev in invalidRevisions {
            XCTAssertThrowsError(try queue.submit(library: library, path: "plan.md", revision: badRev)) { error in
                XCTAssertEqual(error as? MCPReviewQueueError, .invalidRevisionFormat)
                XCTAssertFalse(error.localizedDescription.contains(secretRootName))
            }
        }

        for validPath in ["a.md", "b.markdown", "c.mdown", "d.mkd", "e.html", "f.htm"] {
            XCTAssertTrue(try queue.submit(library: library, path: validPath, revision: validRev))
        }
    }

    // MARK: - Idempotency, Dedup Across Restart & Concurrency

    func testSubmitIdempotencyAndDedupAcrossRestartAndCompletion() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueDedup")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Repo",
            rootPath: workspace.appendingPathComponent("Repo").path
        )
        let rev1 = sha256("# Plan v1\n")
        let rev2 = sha256("# Plan v2\n")

        let queueA = MCPReviewQueue(stateURL: stateURL)
        let queueB = MCPReviewQueue(stateURL: stateURL)

        // First submission is new; duplicate across instances returns false.
        XCTAssertTrue(try queueA.submit(library: library, path: "plan.md", revision: rev1))
        XCTAssertFalse(try queueA.submit(library: library, path: "plan.md", revision: rev1))
        XCTAssertFalse(try queueB.submit(library: library, path: "plan.md", revision: rev1))

        let pending = try queueB.pendingRequests()
        XCTAssertEqual(pending.count, 1)
        let pendingRequest = try XCTUnwrap(pending.first)

        // Complete as applied -> durable dedup persists across fresh queue instances.
        try queueB.complete(pendingRequest, resolution: .applied)
        XCTAssertTrue(try queueB.pendingRequests().isEmpty)
        XCTAssertTrue(queueB.hasAcknowledged(libraryID: library.id, path: "plan.md", revision: rev1))

        let queueAfterRestart = MCPReviewQueue(stateURL: stateURL)
        XCTAssertFalse(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev1))

        // New revision for same path is accepted as new.
        XCTAssertTrue(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev2))
        let pending2 = try queueAfterRestart.pendingRequests()
        XCTAssertEqual(pending2.count, 1)
        let secondRequest = try XCTUnwrap(pending2.first)
        XCTAssertEqual(secondRequest.revision, rev2)

        // Complete as alreadyReviewed -> also durably deduplicated.
        try queueAfterRestart.complete(secondRequest, resolution: .alreadyReviewed)
        XCTAssertFalse(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev2))

        // Stale resolution removes pending without poisoning acknowledged ledger.
        let rev3 = sha256("# Plan v3\n")
        XCTAssertTrue(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev3))
        let pending3 = try queueAfterRestart.pendingRequests()
        XCTAssertEqual(pending3.count, 1)
        let thirdRequest = try XCTUnwrap(pending3.first)
        try queueAfterRestart.complete(thirdRequest, resolution: .stale)
        XCTAssertTrue(try queueAfterRestart.pendingRequests().isEmpty)
        XCTAssertFalse(queueAfterRestart.hasAcknowledged(libraryID: library.id, path: "plan.md", revision: rev3))
        XCTAssertTrue(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev3))
    }

    func testConcurrentSubmissionsAreAtomicAndExactlyOneWins() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueConcurrency")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Concurrent",
            rootPath: workspace.appendingPathComponent("Lib").path
        )
        let rev = sha256("# Concurrent Plan\n")

        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    let queue = MCPReviewQueue(stateURL: stateURL)
                    return try queue.submit(library: library, path: "plan.md", revision: rev)
                }
            }
            var outcomes: [Bool] = []
            for try await value in group {
                outcomes.append(value)
            }
            return outcomes
        }

        XCTAssertEqual(results.filter { $0 }.count, 1, "Exactly one concurrent submit must report new=true.")
        XCTAssertEqual(results.filter { !$0 }.count, 15)

        let queue = MCPReviewQueue(stateURL: stateURL)
        let pending = try queue.pendingRequests()
        XCTAssertEqual(pending.count, 1)
        let pendingRequest = try XCTUnwrap(pending.first)
        XCTAssertEqual(pendingRequest.revision, rev)
    }

    // MARK: - On-Disk Validation & Symlink Escape Defense

    func testReplacementRootCannotInvalidateReviewOrSupplyFileGeneration() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Docs")
        try writeUTF8("plan", to: "plan.md", in: root)
        let library = LibraryRecord(displayName: "Docs", rootPath: root.path,
                                    rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: root)))
        let original = workspace.appendingPathComponent("Original")
        try FileManager.default.moveItem(at: root, to: original)
        try writeUTF8("plan", to: "plan.md", in: root)
        let queue = MCPReviewQueue(stateURL: workspace.appendingPathComponent("state.json"))
        _ = try queue.submit(library: library, path: "plan.md", revision: sha256("plan"))
        let request = try XCTUnwrap(queue.pendingRequests().first)
        XCTAssertNil(request.fileGeneration)
        try writeUTF8("different", to: "plan.md", in: root)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .libraryUnavailable)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.moveItem(at: original, to: root)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .matchesCurrentDisk)
    }

    func testValidateOnDiskRejectsSymlinkEscapesExcludedAndStaleRevisions() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueDiskValidation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("Outside", isDirectory: true)

        let mdText = "# Spec\n\nBody.\n"
        let htmlText = "<!doctype html><html><body><p>Report</p></body></html>"
        let outsideText = "# Outside Secret\n"

        _ = try writeUTF8(mdText, to: "docs/spec.md", in: libRoot)
        _ = try writeUTF8(htmlText, to: "reports/bench.html", in: libRoot)
        let outsideFile = try writeUTF8(outsideText, to: "secret.md", in: outsideDir)

        // Create both a leaf symlink and a directory symlink escaping the library root.
        try FileManager.default.createSymbolicLink(
            at: libRoot.appendingPathComponent("escape.md"),
            withDestinationURL: outsideFile
        )
        try FileManager.default.createSymbolicLink(
            at: libRoot.appendingPathComponent("linked_dir"),
            withDestinationURL: outsideDir
        )

        let library = LibraryRecord(
            displayName: "Lib",
            rootPath: libRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["ignored"]
        )

        let mdReq = MCPReviewRequest(libraryID: library.id, path: "docs/spec.md", revision: sha256(mdText))
        let htmlReq = MCPReviewRequest(libraryID: library.id, path: "reports/bench.html", revision: sha256(htmlText))
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(mdReq, in: library), .matchesCurrentDisk)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(htmlReq, in: library), .matchesCurrentDisk)

        // Stale revision after file mutation.
        let updatedMD = "# Spec\n\nUpdated body.\n"
        _ = try writeUTF8(updatedMD, to: "docs/spec.md", in: libRoot)
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(mdReq, in: library),
            .stale(currentDiskRevision: sha256(updatedMD))
        )

        // Leaf symlink escape blocked by O_NOFOLLOW.
        let leafEscapeReq = MCPReviewRequest(libraryID: library.id, path: "escape.md", revision: sha256(outsideText))
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(leafEscapeReq, in: library), .stale(currentDiskRevision: nil))

        // Intermediate directory symlink escape blocked by O_NOFOLLOW.
        let dirEscapeReq = MCPReviewRequest(
            libraryID: library.id,
            path: "linked_dir/secret.md",
            revision: sha256(outsideText)
        )
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(dirEscapeReq, in: library), .stale(currentDiskRevision: nil))

        // Excluded file rejected.
        _ = try writeUTF8("# Draft\n", to: "ignored/draft.md", in: libRoot)
        let excludedReq = MCPReviewRequest(
            libraryID: library.id,
            path: "ignored/draft.md",
            revision: sha256("# Draft\n")
        )
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(excludedReq, in: library), .stale(currentDiskRevision: nil))

        // Missing library root reports .libraryUnavailable.
        let missingLib = LibraryRecord(
            displayName: "Missing",
            rootPath: workspace.appendingPathComponent("DoesNotExist").path
        )
        let missingReq = MCPReviewRequest(libraryID: missingLib.id, path: "a.md", revision: sha256("a"))
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(missingReq, in: missingLib), .libraryUnavailable)
    }

    func testValidateOnDiskMarksCaseOnlyRenamesAsStaleAndPreservesExactCaseUnicodeParity() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueCaseRenameValidation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)

        let planText = "# Migration Plan\n\nSame bytes across case-only rename.\n"
        let leafText = "# Leaf Note\n\nSame bytes.\n"
        let dirText = "# Dir Item\n\nSame bytes.\n"
        let unicodeText = "# Cafe Notes\n\nNFC vs NFD.\n"

        _ = try writeUTF8(planText, to: "plans/migration.md", in: libRoot)
        _ = try writeUTF8(leafText, to: "docs/note.md", in: libRoot)
        _ = try writeUTF8(dirText, to: "sub/item.md", in: libRoot)
        _ = try writeUTF8(unicodeText, to: "Unicode/Cafe\u{0301}.md", in: libRoot)

        let planRev = sha256(planText)
        let leafRev = sha256(leafText)
        let dirRev = sha256(dirText)
        let unicodeRev = sha256(unicodeText)

        let library = LibraryRecord(displayName: "CaseRenameLib", rootPath: libRoot.path)
        let caseSensitive = try isCaseSensitiveVolume(for: library)

        let oldPlanReq = MCPReviewRequest(libraryID: library.id, path: "plans/migration.md", revision: planRev)
        let oldLeafReq = MCPReviewRequest(libraryID: library.id, path: "docs/note.md", revision: leafRev)
        let oldDirReq = MCPReviewRequest(libraryID: library.id, path: "sub/item.md", revision: dirRev)

        XCTAssertEqual(MCPReviewQueue.validateOnDisk(oldPlanReq, in: library), .matchesCurrentDisk)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(oldLeafReq, in: library), .matchesCurrentDisk)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(oldDirReq, in: library), .matchesCurrentDisk)

        // Perform case-only renames (both directory + leaf, leaf-only, and directory-only) without changing bytes.
        let fm = FileManager.default
        try fm.moveItem(
            at: libRoot.appendingPathComponent("plans", isDirectory: true),
            to: libRoot.appendingPathComponent("Plans", isDirectory: true)
        )
        try fm.moveItem(
            at: libRoot.appendingPathComponent("Plans/migration.md"),
            to: libRoot.appendingPathComponent("Plans/Migration.md")
        )
        try fm.moveItem(
            at: libRoot.appendingPathComponent("docs/note.md"),
            to: libRoot.appendingPathComponent("docs/Note.md")
        )
        try fm.moveItem(
            at: libRoot.appendingPathComponent("sub", isDirectory: true),
            to: libRoot.appendingPathComponent("Sub", isDirectory: true)
        )

        // Verify companion helper reports both revision and canonical on-disk path.
        let pinnedRootAfter = try PinnedFileAccess.openPinnedRoot(for: library)
        defer { pinnedRootAfter.close() }
        if !caseSensitive {
            let hashed = try PinnedFileAccess.inspectFileUnderPinnedRoot(
                pinnedRoot: pinnedRootAfter,
                library: library,
                path: "plans/migration.md"
            )
            XCTAssertEqual(hashed.revision, planRev)
            XCTAssertEqual(hashed.canonicalPath, "Plans/Migration.md")

            let hashedDir = try PinnedFileAccess.inspectFileUnderPinnedRoot(
                pinnedRoot: pinnedRootAfter,
                library: library,
                path: "sub/item.md"
            )
            XCTAssertEqual(hashedDir.revision, dirRev)
            XCTAssertEqual(hashedDir.canonicalPath, "Sub/item.md")
        }

        // Old-casing requests must validate as `.stale` (carrying actual disk revision on case-insensitive APFS).
        let expectedStalePlan: MCPReviewDiskValidation = caseSensitive
            ? .stale(currentDiskRevision: nil)
            : .stale(currentDiskRevision: planRev)
        let expectedStaleLeaf: MCPReviewDiskValidation = caseSensitive
            ? .stale(currentDiskRevision: nil)
            : .stale(currentDiskRevision: leafRev)
        let expectedStaleDir: MCPReviewDiskValidation = caseSensitive
            ? .stale(currentDiskRevision: nil)
            : .stale(currentDiskRevision: dirRev)

        XCTAssertEqual(MCPReviewQueue.validateOnDisk(oldPlanReq, in: library), expectedStalePlan)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(oldLeafReq, in: library), expectedStaleLeaf)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(oldDirReq, in: library), expectedStaleDir)

        // Requests using the current canonical casing still validate as `.matchesCurrentDisk`.
        let newPlanReq = MCPReviewRequest(libraryID: library.id, path: "Plans/Migration.md", revision: planRev)
        let newLeafReq = MCPReviewRequest(libraryID: library.id, path: "docs/Note.md", revision: leafRev)
        let newDirReq = MCPReviewRequest(libraryID: library.id, path: "Sub/item.md", revision: dirRev)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(newPlanReq, in: library), .matchesCurrentDisk)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(newLeafReq, in: library), .matchesCurrentDisk)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(newDirReq, in: library), .matchesCurrentDisk)

        // Exact-case Unicode NFC/NFD parity matches; wrong-case Unicode variant is stale.
        let nfcReq = MCPReviewRequest(libraryID: library.id, path: "Unicode/Caf\u{00E9}.md", revision: unicodeRev)
        let nfdReq = MCPReviewRequest(libraryID: library.id, path: "Unicode/Cafe\u{0301}.md", revision: unicodeRev)
        let wrongCaseUnicodeReq = MCPReviewRequest(
            libraryID: library.id,
            path: "unicode/cafe\u{0301}.md",
            revision: unicodeRev
        )
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(nfcReq, in: library), .matchesCurrentDisk)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(nfdReq, in: library), .matchesCurrentDisk)
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(wrongCaseUnicodeReq, in: library),
            caseSensitive ? .stale(currentDiskRevision: nil) : .stale(currentDiskRevision: unicodeRev)
        )
    }

    func testValidateOnDiskRejectsSymlinkLibraryRootsAndCaseAliasedExclusions() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueSymlinkAndCaseExclusions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let targetDir = workspace.appendingPathComponent("PrivateTarget", isDirectory: true)
        let subLibDir = targetDir.appendingPathComponent("SubLib", isDirectory: true)
        let secretText = "# Private Vault\n"
        _ = try writeUTF8(secretText, to: "secret.md", in: targetDir)
        _ = try writeUTF8(secretText, to: "secret.md", in: subLibDir)

        let symlinkRoot = workspace.appendingPathComponent("SwappedRoot", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: targetDir)

        // 1. Leaf-symlink library root (with and without trailing slash) -> .libraryUnavailable.
        let libWithoutSlash = LibraryRecord(displayName: "Swapped", rootPath: symlinkRoot.path)
        let libWithSlash = LibraryRecord(
            id: libWithoutSlash.id,
            displayName: "Swapped",
            rootPath: symlinkRoot.path + "/"
        )

        let req = MCPReviewRequest(
            libraryID: libWithoutSlash.id,
            path: "secret.md",
            revision: sha256(secretText)
        )
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(req, in: libWithoutSlash),
            .libraryUnavailable,
            "Leaf-symlink library root must be rejected rather than followed."
        )
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(req, in: libWithSlash),
            .libraryUnavailable,
            "Leaf-symlink library root with trailing slash must also be rejected."
        )

        // 2. Ancestor-symlink library root -> .libraryUnavailable.
        let ancestorSymlinkLib = LibraryRecord(
            displayName: "AncestorSwapped",
            rootPath: symlinkRoot.appendingPathComponent("SubLib", isDirectory: true).path
        )
        let ancestorReq = MCPReviewRequest(
            libraryID: ancestorSymlinkLib.id,
            path: "secret.md",
            revision: sha256(secretText)
        )
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(ancestorReq, in: ancestorSymlinkLib),
            .libraryUnavailable,
            "Ancestor-symlink library root must be rejected rather than followed."
        )

        // 3. Case-aliased excluded path on a case-insensitive volume -> .stale(currentDiskRevision: nil).
        let canonicalWorkspace = LibraryFileSystem.canonicalDirectoryURL(for: workspace)
        let values = try canonicalWorkspace.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        if values.volumeSupportsCaseSensitiveNames == false {
            let realLibDir = canonicalWorkspace.appendingPathComponent("CaseLib", isDirectory: true)
            let draftText = "# Draft Plan\n"
            _ = try writeUTF8(draftText, to: "Drafts/plan.md", in: realLibDir)

            let caseLib = LibraryRecord(
                displayName: "CaseLib",
                rootPath: realLibDir.path,
                exclusions: LibraryRecord.defaultExclusions + ["drafts"]
            )
            let caseAliasedReq = MCPReviewRequest(
                libraryID: caseLib.id,
                path: "Drafts/plan.md",
                revision: sha256(draftText)
            )
            XCTAssertEqual(
                MCPReviewQueue.validateOnDisk(caseAliasedReq, in: caseLib),
                .stale(currentDiskRevision: nil),
                "Case-aliased excluded path Drafts/plan.md must be rejected when exclusion 'drafts' is configured."
            )
        }
    }

    func testPruneLibrariesRemovesOnlyUnlistedPendingAndAcknowledgedEntries() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueuePruneLibraries")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let libA = LibraryRecord(displayName: "A", rootPath: workspace.appendingPathComponent("A").path)
        let libB = LibraryRecord(displayName: "B", rootPath: workspace.appendingPathComponent("B").path)
        let libC = LibraryRecord(displayName: "C", rootPath: workspace.appendingPathComponent("C").path)

        let queue = MCPReviewQueue(stateURL: stateURL)
        let revA = sha256("A")
        let revB1 = sha256("B1")
        let revB2 = sha256("B2")
        let revC = sha256("C")

        XCTAssertTrue(try queue.submit(library: libA, path: "a.md", revision: revA))
        XCTAssertTrue(try queue.submit(library: libB, path: "b1.md", revision: revB1))
        XCTAssertTrue(try queue.submit(library: libB, path: "b2.md", revision: revB2))
        XCTAssertTrue(try queue.submit(library: libC, path: "c.md", revision: revC))

        let pendingB = try queue.pendingRequests(forLibraryID: libB.id)
        let b1Req = try XCTUnwrap(pendingB.first { $0.path == "b1.md" })
        try queue.complete(b1Req, resolution: .applied)
        XCTAssertTrue(queue.hasAcknowledged(libraryID: libB.id, path: "b1.md", revision: revB1))

        try queue.pruneLibraries(keeping: [libA.id, libC.id])

        XCTAssertEqual(try queue.pendingRequests(forLibraryID: libA.id).count, 1)
        XCTAssertEqual(try queue.pendingRequests(forLibraryID: libC.id).count, 1)
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: libB.id).isEmpty)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: libB.id, path: "b1.md", revision: revB1))
    }

    // MARK: - Direct Wake Stream & Library Purge

    func testWakeStreamWakesDirectlyFromSharedQueueAndCleansUpOnTermination() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueWake")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let content = "# Unchanged\n\nAlready on disk.\n"
        _ = try writeUTF8(content, to: "unchanged.md", in: libRoot)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)

        let sharedQueue = MCPReviewQueue(stateURL: stateURL)
        let wakeA = expectation(description: "First wakeStream receives direct wake")
        let wakeB = expectation(description: "Second wakeStream receives direct wake")
        let taskA: Task<Void, Never>
        let taskB: Task<Void, Never>
        do {
            let streamA = sharedQueue.wakeStream()
            let streamB = sharedQueue.wakeStream()
            XCTAssertEqual(sharedQueue.wakeSubscriberCountForTesting, 2)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: sharedQueue.queueDirectoryURL.path),
                "Subscribing to wakeStream must not touch the filesystem before a submission."
            )

            taskA = Task {
                for await _ in streamA {
                    wakeA.fulfill()
                    break
                }
            }
            taskB = Task {
                for await _ in streamB {
                    wakeB.fulfill()
                    // Stay suspended until cancelled to exercise onTermination via task cancellation.
                }
            }
        }
        defer {
            taskA.cancel()
            taskB.cancel()
        }

        // A value copy of the shared queue (as passed into MCPLiveToolHandler) wakes all active
        // streams directly in-process while the library directory stays untouched.
        let producerCopy = sharedQueue
        let isNew = try producerCopy.submit(
            library: library,
            path: "unchanged.md",
            revision: sha256(content)
        )
        XCTAssertTrue(isNew)

        guard await XCTWaiter().fulfillment(of: [wakeA, wakeB], timeout: 3) == .completed else {
            return XCTFail("Timed out waiting for both wake streams to receive the submission")
        }
        await taskA.value
        taskB.cancel()
        await taskB.value
        XCTAssertEqual(sharedQueue.wakeSubscriberCountForTesting, 0)

        let pending = try sharedQueue.pendingRequests()
        XCTAssertEqual(pending.count, 1)
        let pendingRequest = try XCTUnwrap(pending.first)
        XCTAssertEqual(pendingRequest.path, "unchanged.md")

        // Separate queue instances still share durable storage on disk (crash/restart recovery).
        let reloadedQueue = MCPReviewQueue(stateURL: stateURL)
        let reloadedPending = try reloadedQueue.pendingRequests()
        XCTAssertEqual(reloadedPending.count, 1)
        let reloadedRequest = try XCTUnwrap(reloadedPending.first)
        XCTAssertEqual(reloadedRequest.id, pendingRequest.id)
    }

    func testWakeStreamBuffersWakeArrivingDuringActiveDrain() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueWakeBuffer")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)

        var queue: MCPReviewQueue? = MCPReviewQueue(stateURL: stateURL)
        let enteredFirstDrain = expectation(description: "Consumer entered first drain")
        let sawFollowUpWake = expectation(description: "Consumer drained every buffered wake")
        let gate = AsyncStream<Void>.makeStream()

        let consumer: Task<Int, Never>
        do {
            let stream = try XCTUnwrap(queue).wakeStream()
            consumer = Task {
                var wakes = 0
                for await _ in stream {
                    wakes += 1
                    if wakes == 1 {
                        enteredFirstDrain.fulfill()
                        for await _ in gate.stream {
                            break
                        }
                    }
                }
                sawFollowUpWake.fulfill()
                return wakes
            }
        }
        defer { consumer.cancel() }

        XCTAssertTrue(try XCTUnwrap(queue).submit(library: library, path: "first.md", revision: sha256("# First\n")))
        guard await XCTWaiter().fulfillment(of: [enteredFirstDrain], timeout: 3) == .completed else {
            return XCTFail("Timed out waiting for the first drain to start")
        }

        // Burst submissions during an active drain coalesce into one buffered follow-up wake.
        XCTAssertTrue(try XCTUnwrap(queue).submit(library: library, path: "second.md", revision: sha256("# Second\n")))
        XCTAssertTrue(try XCTUnwrap(queue).submit(library: library, path: "third.md", revision: sha256("# Third\n")))
        // Releasing the queue finishes the stream, so the consumer can count every buffered wake.
        queue = nil
        gate.continuation.yield(())
        gate.continuation.finish()

        guard await XCTWaiter().fulfillment(of: [sawFollowUpWake], timeout: 3) == .completed else {
            return XCTFail("Timed out waiting for the buffered follow-up wake")
        }
        let wakeCount = await consumer.value
        XCTAssertEqual(wakeCount, 2)
        XCTAssertEqual(try MCPReviewQueue(stateURL: stateURL).pendingRequests(forLibraryID: library.id).count, 3)
    }

    func testWakeStreamFinishesCleanlyWhenQueueReleases() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueWakeDeinit")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let heldStream: AsyncStream<Void>
        do {
            let localQueue = MCPReviewQueue(stateURL: stateURL)
            heldStream = localQueue.wakeStream()
            XCTAssertEqual(localQueue.wakeSubscriberCountForTesting, 1)
        }

        let finished = expectation(description: "wakeStream finishes when queue releases")
        let consumer = Task {
            var count = 0
            for await _ in heldStream {
                count += 1
            }
            if !Task.isCancelled { finished.fulfill() }
            return count
        }

        let result = await XCTWaiter().fulfillment(of: [finished], timeout: 2)
        if result != .completed { consumer.cancel() }
        let count = await consumer.value
        XCTAssertEqual(count, 0)
        XCTAssertEqual(result, .completed, "Expected the wake stream to finish after queue release")
    }

    func testRemoveLibraryPurgesOnlyTargetLibraryEntries() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueuePurge")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let libA = LibraryRecord(displayName: "A", rootPath: workspace.appendingPathComponent("A").path)
        let libB = LibraryRecord(displayName: "B", rootPath: workspace.appendingPathComponent("B").path)

        let queue = MCPReviewQueue(stateURL: stateURL)
        let revA1 = sha256("A1")
        let revA2 = sha256("A2")
        let revB1 = sha256("B1")

        XCTAssertTrue(try queue.submit(library: libA, path: "a1.md", revision: revA1))
        XCTAssertTrue(try queue.submit(library: libA, path: "a2.md", revision: revA2))
        XCTAssertTrue(try queue.submit(library: libB, path: "b1.md", revision: revB1))

        let pendingA = try queue.pendingRequests(forLibraryID: libA.id)
        XCTAssertEqual(pendingA.count, 2)
        let firstInA = try XCTUnwrap(pendingA.first)
        try queue.complete(firstInA, resolution: .applied)

        try queue.removeLibrary(libA.id)

        XCTAssertTrue(try queue.pendingRequests(forLibraryID: libA.id).isEmpty)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: libA.id, path: "a1.md", revision: revA1))
        XCTAssertEqual(try queue.pendingRequests(forLibraryID: libB.id).count, 1)
    }

    func testCompleteDoesNotRecreateAcknowledgedEntryAfterRemoveLibraryPurge() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueCompleteAfterPurge")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let lib = LibraryRecord(displayName: "Removed", rootPath: workspace.appendingPathComponent("Removed").path)
        let queue = MCPReviewQueue(stateURL: stateURL)
        let rev = sha256("# Plan\n")

        XCTAssertTrue(try queue.submit(library: lib, path: "plan.md", revision: rev))
        let captured = try XCTUnwrap(try queue.pendingRequests(forLibraryID: lib.id).first)

        // Simulate concurrent removal purging the library before an in-flight completion runs.
        try queue.removeLibrary(lib.id)
        try queue.complete(captured, resolution: .applied)
        try queue.complete(captured, resolution: .alreadyReviewed)

        XCTAssertTrue(try queue.pendingRequests(forLibraryID: lib.id).isEmpty)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: lib.id, path: "plan.md", revision: rev))
        let ackFiles = (try? FileManager.default.contentsOfDirectory(atPath: queue.acknowledgedDirectoryURL.path)) ?? []
        XCTAssertTrue(ackFiles.filter { $0.hasSuffix(".json") }.isEmpty)
    }

    // MARK: - ReviewInboxStore.applyReviewRequest & Presentation Adapter

    func testReviewInboxStoreApplyReviewRequestSemanticsAndRestartDedup() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewInboxMCPRequest")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let reviewDir = workspace.appendingPathComponent("Review", isDirectory: true)
        let libID = UUID()
        let unreadBaselineID = DocumentID(libraryID: libID, relativePath: "docs/unread-base.md")
        let readBaselineID = DocumentID(libraryID: libID, relativePath: "docs/read-base.md")
        let htmlReportID = DocumentID(libraryID: libID, relativePath: "reports/bench.html")

        let revUnread = sha256("# Unread Base\n")
        let revRead = sha256("# Read Base\n")
        let revHTML1 = sha256("<!doctype html><html><body>v1</body></html>")
        let revHTML2 = sha256("<!doctype html><html><body>v2</body></html>")

        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let t1 = t0.addingTimeInterval(10)
        let t2 = t0.addingTimeInterval(20)
        let t3 = t0.addingTimeInterval(30)

        let store = try ReviewInboxStore(storageDirectoryURL: reviewDir)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [
                    ReviewSnapshotDocument(id: unreadBaselineID, title: "unread-base", contentRevision: revUnread),
                    ReviewSnapshotDocument(id: readBaselineID, title: "read-base", contentRevision: revRead),
                    ReviewSnapshotDocument(id: htmlReportID, title: "bench", format: .html, contentRevision: revHTML1)
                ],
                capturedAt: t0
            )
        )

        // Read `read-base.md` while it is still `.baseline`.
        let readResult = try await store.markRead(
            documentID: readBaselineID,
            expectedRevision: revRead,
            sourceText: "# Read Base\n",
            at: t1
        )
        XCTAssertTrue(readResult.isApplied)
        let readBaseBefore = await store.documentState(for: readBaselineID)
        XCTAssertEqual(readBaseBefore?.status, .baseline)
        XCTAssertEqual(readBaseBefore?.isCurrentRevisionRead, true)

        // 1. Unread baseline document -> promoted to `.unread` with `.reviewRequested`.
        let reqUnread = try await store.applyReviewRequest(
            documentID: unreadBaselineID,
            expectedRevision: revUnread,
            at: t2
        )
        guard case .requested(let unreadState) = reqUnread else {
            return XCTFail("Expected .requested, got \(reqUnread)")
        }
        XCTAssertEqual(unreadState.status, .unread)
        XCTAssertEqual(unreadState.inboxReason, .reviewRequested)
        XCTAssertTrue(unreadState.isCurrentRevisionReviewRequested)
        XCTAssertFalse(unreadState.isCurrentRevisionRead)
        XCTAssertFalse(unreadState.isCurrentRevisionReviewed)

        // 2. Already-read baseline document -> promoted to `.readPendingReview` (preserves read/review separation!).
        let reqRead = try await store.applyReviewRequest(
            documentID: readBaselineID,
            expectedRevision: revRead,
            at: t2
        )
        guard case .requested(let readState) = reqRead else {
            return XCTFail("Expected .requested, got \(reqRead)")
        }
        XCTAssertEqual(readState.status, .readPendingReview)
        XCTAssertEqual(readState.inboxReason, .reviewRequested)
        XCTAssertTrue(readState.isCurrentRevisionRead)
        XCTAssertFalse(readState.isCurrentRevisionReviewed)
        XCTAssertTrue(readState.isCurrentRevisionReviewRequested)

        // 3. Stale revision rejected.
        let staleOutcome = try await store.applyReviewRequest(
            documentID: htmlReportID,
            expectedRevision: revHTML2,
            at: t2
        )
        XCTAssertEqual(
            staleOutcome,
            .rejected(.staleRevision(documentID: htmlReportID, expectedRevision: revHTML2, currentRevision: revHTML1))
        )

        // 4. Presentation adapter exposes `.reviewRequested` badge and summary cleanly.
        let presentDocs = await store.documents(in: libID, filter: .allPresent)
        let rows = ReviewInboxPresentationAdapter.makeRowItems(from: presentDocs, libraryNamesByID: [libID: "Project"])
        XCTAssertEqual(rows.count, 2, "Untouched baseline bench.html must remain out of inbox.")
        let unreadRow = try XCTUnwrap(rows.first { $0.documentID == unreadBaselineID })
        XCTAssertEqual(unreadRow.changeKind, .reviewRequested)
        XCTAssertEqual(unreadRow.changeSummary, "Review requested")
        XCTAssertTrue(unreadRow.isReviewRequested)
        XCTAssertTrue(unreadRow.isUnread)
        XCTAssertTrue(unreadRow.needsReview)

        let readRow = try XCTUnwrap(rows.first { $0.documentID == readBaselineID })
        XCTAssertEqual(readRow.changeKind, .reviewRequested)
        XCTAssertTrue(readRow.isReadPendingReview)
        XCTAssertTrue(readRow.isReviewRequested)

        // 5. Mark `unread-base.md` explicitly reviewed -> repeat review request for same revision leaves it `.reviewed`!
        let reviewedResult = try await store.markReviewed(
            documentID: unreadBaselineID,
            expectedRevision: revUnread,
            at: t3
        )
        XCTAssertTrue(reviewedResult.isApplied)

        // Reload store from disk to verify persistence and dedup across restart.
        let reloadedStore = try ReviewInboxStore(storageDirectoryURL: reviewDir)
        let historyCountBefore = await reloadedStore.history(forLibraryID: libID).count

        let dupReadOutcome = try await reloadedStore.applyReviewRequest(
            documentID: readBaselineID,
            expectedRevision: revRead,
            at: t3
        )
        guard case .alreadyRequested(let dupReadState) = dupReadOutcome else {
            return XCTFail("Expected .alreadyRequested after restart, got \(dupReadOutcome)")
        }
        XCTAssertEqual(dupReadState.status, .readPendingReview)

        let alreadyReviewedOutcome = try await reloadedStore.applyReviewRequest(
            documentID: unreadBaselineID,
            expectedRevision: revUnread,
            at: t3
        )
        guard case .alreadyReviewed(let stillReviewedState) = alreadyReviewedOutcome else {
            return XCTFail("Expected .alreadyReviewed, got \(alreadyReviewedOutcome)")
        }
        XCTAssertEqual(stillReviewedState.status, .reviewed)
        XCTAssertTrue(stillReviewedState.isCurrentRevisionReviewed)
        let historyCountAfter = await reloadedStore.history(forLibraryID: libID).count
        XCTAssertEqual(historyCountAfter, historyCountBefore, "Deduplicated requests must not append duplicate history.")

        // 6. Re-review on change: personal HTML edit leaves the reviewed v1 submission resolved
        // (current revision unreviewed, out of pending, no new request), and a fresh explicit
        // review request surfaces v2 as a pending `.reviewRequested` row.
        _ = try await reloadedStore.applyReviewRequest(documentID: htmlReportID, expectedRevision: revHTML1, at: t2)
        _ = try await reloadedStore.markReviewed(documentID: htmlReportID, expectedRevision: revHTML1, at: t3)
        let htmlV1State = await reloadedStore.documentState(for: htmlReportID)
        XCTAssertEqual(htmlV1State?.status, .reviewed)

        _ = try await reloadedStore.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [
                    ReviewSnapshotDocument(id: unreadBaselineID, title: "unread-base", contentRevision: revUnread),
                    ReviewSnapshotDocument(id: readBaselineID, title: "read-base", contentRevision: revRead),
                    ReviewSnapshotDocument(id: htmlReportID, title: "bench", format: .html, contentRevision: revHTML2)
                ],
                capturedAt: t3.addingTimeInterval(10)
            )
        )
        let htmlV2BeforeReqState = await reloadedStore.documentState(for: htmlReportID)
        let htmlV2BeforeReq = try XCTUnwrap(htmlV2BeforeReqState)
        XCTAssertEqual(htmlV2BeforeReq.status, .reviewed)
        XCTAssertFalse(htmlV2BeforeReq.isPendingInInbox)
        XCTAssertFalse(htmlV2BeforeReq.isCurrentRevisionReviewed)
        XCTAssertFalse(htmlV2BeforeReq.isCurrentRevisionReviewRequested)
        XCTAssertTrue(htmlV2BeforeReq.isModifiedSinceSubmission)
        let pendingBeforeReq = await reloadedStore.documents(in: libID, filter: .pending)
        XCTAssertFalse(pendingBeforeReq.contains { $0.id == htmlReportID })

        let htmlV2Outcome = try await reloadedStore.applyReviewRequest(
            documentID: htmlReportID,
            expectedRevision: revHTML2,
            at: t3.addingTimeInterval(11)
        )
        guard case .requested(let htmlV2State) = htmlV2Outcome else {
            return XCTFail("Expected .requested for updated HTML report v2, got \(htmlV2Outcome)")
        }
        XCTAssertEqual(htmlV2State.status, .unread)
        XCTAssertTrue(htmlV2State.isPendingInInbox)
        XCTAssertEqual(htmlV2State.inboxReason, .reviewRequested)
        XCTAssertTrue(htmlV2State.isCurrentRevisionReviewRequested)
        XCTAssertFalse(htmlV2State.isCurrentRevisionReviewed)
        XCTAssertFalse(htmlV2State.isModifiedSinceSubmission)
        let pendingAfterReq = await reloadedStore.documents(in: libID, filter: .pending)
        XCTAssertTrue(pendingAfterReq.contains { $0.id == htmlReportID })

        let updatedRows = ReviewInboxPresentationAdapter.makeRowItems(
            from: [htmlV2State],
            libraryNamesByID: [libID: "Project"]
        )
        let updatedRow = try XCTUnwrap(updatedRows.first)
        XCTAssertEqual(updatedRow.changeKind, .reviewRequested)
        XCTAssertTrue(updatedRow.isReviewRequested)
        XCTAssertTrue(updatedRow.needsReview)
        XCTAssertTrue(updatedRow.isUnread)
        XCTAssertEqual(updatedRow.changeSummary, "Review requested")
    }

    // MARK: - Metadata, Legacy Compatibility, Enrichment & Concurrency Semantics

    func testOptionalMetadataAndIsAutomaticRoundTrip() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueMetadataAndLegacy")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Repo",
            rootPath: workspace.appendingPathComponent("Repo").path
        )
        let queue = MCPReviewQueue(stateURL: stateURL)
        let rev1 = sha256("# Plan v1\n")
        let rev2 = sha256("# Plan v2\n")
        let uuid = "550e8400-e29b-41d4-a716-446655440000"
        let timestamp = Date(timeIntervalSince1970: 1_750_000_100)

        let richMeta = ReviewSubmissionMetadata(
            title: "  Rollout\nPlan  ",
            message: "Added rollback steps.\r\nPlease check section 3.",
            agent: "Codex CLI",
            session: ReviewSessionReference(provider: "codex", id: uuid)
        )

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "docs/plan.md",
                revision: rev1,
                requestedAt: timestamp,
                metadata: richMeta,
                isAutomatic: false
            )
        )

        // Empty metadata collapses to nil on disk.
        let emptyMeta = ReviewSubmissionMetadata(
            title: "   ",
            message: "\u{202E}\u{0000}",
            session: nil
        )
        XCTAssertTrue(emptyMeta.isEmpty)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "docs/auto.md",
                revision: rev2,
                requestedAt: timestamp.addingTimeInterval(1),
                metadata: emptyMeta,
                isAutomatic: true
            )
        )

        let reloaded = MCPReviewQueue(stateURL: stateURL)
        let pending = try reloaded.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(pending.count, 2)

        let explicitReq = try XCTUnwrap(pending.first { $0.path == "docs/plan.md" })
        XCTAssertFalse(explicitReq.isAutomatic)
        XCTAssertEqual(explicitReq.metadata?.title, "Rollout Plan")
        XCTAssertEqual(explicitReq.metadata?.message, "Added rollback steps.\nPlease check section 3.")
        XCTAssertEqual(explicitReq.metadata?.agent, "Codex CLI")
        XCTAssertEqual(explicitReq.metadata?.session?.codexURL?.absoluteString, "codex://threads/\(uuid)")

        let autoReq = try XCTUnwrap(pending.first { $0.path == "docs/auto.md" })
        XCTAssertTrue(autoReq.isAutomatic)
        XCTAssertNil(autoReq.metadata)
        let autoData = try Data(contentsOf: queue.pendingDirectoryURL.appendingPathComponent("\(autoReq.id).json"))
        let autoObject = try XCTUnwrap(JSONSerialization.jsonObject(with: autoData) as? [String: Any])
        XCTAssertEqual(autoObject["path"] as? String, "docs/auto.md")
        XCTAssertNil(autoObject["metadata"], "Empty metadata must not be written to disk.")
    }

    func testAutoToExplicitEnrichmentBeforeAndAfterReceiptWithoutDuplicateRows() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueAutoToExplicit")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Repo",
            rootPath: workspace.appendingPathComponent("Repo").path
        )
        let queue = MCPReviewQueue(stateURL: stateURL)
        let rev1 = sha256("# Auto Before Receipt\n")
        let rev2 = sha256("# Auto Before Receipt Without Meta\n")
        let rev3 = sha256("# Auto After Receipt\n")
        let t0 = Date(timeIntervalSince1970: 1_750_000_200)
        let uuid = "0194b1c2-3d4e-7f5a-8b9c-0d1e2f3a4b5c"

        let meta = ReviewSubmissionMetadata(
            title: "Migration rollback checklist",
            message: String(repeating: "Verify rollback step. ", count: 40),
            agent: "Claude Code",
            session: ReviewSessionReference(provider: "claude-code", id: uuid)
        )

        // 1. Before receipt: automatic write -> explicit request_review with metadata enriches single pending item.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "plan.md",
                revision: rev1,
                requestedAt: t0,
                metadata: nil,
                isAutomatic: true
            )
        )
        let initialPending = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(initialPending.count, 1)
        let initialRequest = try XCTUnwrap(initialPending.first)
        XCTAssertTrue(initialRequest.isAutomatic)
        XCTAssertNil(initialRequest.metadata)

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "plan.md",
                revision: rev1,
                requestedAt: t0.addingTimeInterval(2),
                metadata: meta,
                isAutomatic: false
            )
        )
        let enrichedPending = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(enrichedPending.count, 1, "Enrichment must never duplicate the pending request.")
        let enrichedRequest = try XCTUnwrap(enrichedPending.first)
        XCTAssertEqual(enrichedRequest.id, initialRequest.id)
        XCTAssertFalse(enrichedRequest.isAutomatic)
        XCTAssertEqual(enrichedRequest.metadata, meta)

        // Duplicate explicit retry, nil-metadata retry, or automatic write must NOT downgrade or clobber metadata.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "plan.md",
                revision: rev1,
                requestedAt: t0.addingTimeInterval(3),
                metadata: meta,
                isAutomatic: false
            )
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "plan.md",
                revision: rev1,
                requestedAt: t0.addingTimeInterval(4),
                metadata: nil,
                isAutomatic: false
            )
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "plan.md",
                revision: rev1,
                requestedAt: t0.addingTimeInterval(5),
                metadata: nil,
                isAutomatic: true
            )
        )
        let unchangedPending = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(unchangedPending.count, 1)
        let unchangedRequest = try XCTUnwrap(unchangedPending.first)
        XCTAssertFalse(unchangedRequest.isAutomatic)
        XCTAssertEqual(unchangedRequest.metadata, meta)
        try queue.complete(unchangedRequest, resolution: .applied, completedAt: t0.addingTimeInterval(6))

        // 2. Before receipt: automatic write -> explicit request_review WITHOUT metadata still upgrades isAutomatic.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "no-meta.md",
                revision: rev2,
                requestedAt: t0,
                isAutomatic: true
            )
        )
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "no-meta.md",
                revision: rev2,
                requestedAt: t0.addingTimeInterval(1),
                isAutomatic: false
            )
        )
        let upgradedNoMeta = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "no-meta.md" }
        )
        XCTAssertFalse(upgradedNoMeta.isAutomatic)
        XCTAssertNil(upgradedNoMeta.metadata)
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "no-meta.md",
                revision: rev2,
                requestedAt: t0.addingTimeInterval(2),
                isAutomatic: false
            )
        )
        try queue.complete(upgradedNoMeta, resolution: .applied, completedAt: t0.addingTimeInterval(3))

        // 3. After receipt: automatic write delivered & acknowledged -> explicit request_review enriches cleanly.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "after-receipt.md",
                revision: rev3,
                requestedAt: t0,
                isAutomatic: true
            )
        )
        let autoBeforeAck = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "after-receipt.md" }
        )
        try queue.complete(autoBeforeAck, resolution: .applied, completedAt: t0.addingTimeInterval(1))
        XCTAssertTrue(queue.hasAcknowledged(libraryID: library.id, path: "after-receipt.md", revision: rev3))

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "after-receipt.md",
                revision: rev3,
                requestedAt: t0.addingTimeInterval(2),
                metadata: meta,
                isAutomatic: false
            )
        )
        let postReceiptPending = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(postReceiptPending.count, 1)
        let postReceiptRequest = try XCTUnwrap(postReceiptPending.first)
        XCTAssertEqual(postReceiptRequest.id, autoBeforeAck.id)
        XCTAssertFalse(postReceiptRequest.isAutomatic)
        XCTAssertEqual(postReceiptRequest.metadata, meta)

        try queue.complete(postReceiptRequest, resolution: .applied, completedAt: t0.addingTimeInterval(3))

        // Receipt footprint stays small and never duplicates raw metadata prose on disk.
        let receiptURL = queue.acknowledgedDirectoryURL.appendingPathComponent("\(autoBeforeAck.id).json")
        let receiptData = try Data(contentsOf: receiptURL)
        let receiptText = try XCTUnwrap(String(data: receiptData, encoding: .utf8))
        XCTAssertLessThan(receiptData.count, 600, "Receipt JSON must stay compact.")
        XCTAssertFalse(receiptText.contains("Verify rollback step"))
        XCTAssertFalse(receiptText.contains(uuid))

        // Retries after explicit completion are deduplicated.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "after-receipt.md",
                revision: rev3,
                requestedAt: t0.addingTimeInterval(4),
                metadata: meta,
                isAutomatic: false
            )
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "after-receipt.md",
                revision: rev3,
                requestedAt: t0.addingTimeInterval(5),
                metadata: nil,
                isAutomatic: false
            )
        )
    }

    func testExplicitInitialRequestWithoutMetadataEnrichesIncrementallyWithoutNilClobber() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueExplicitEnrichment")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Repo",
            rootPath: workspace.appendingPathComponent("Repo").path
        )
        let queue = MCPReviewQueue(stateURL: stateURL)
        let rev = sha256("# Explicit Spec\n")
        let t0 = Date(timeIntervalSince1970: 1_750_000_300)
        let uuid = "550e8400-e29b-41d4-a716-446655440000"

        // Initial explicit request without metadata -> delivered & acknowledged.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "spec.md",
                revision: rev,
                requestedAt: t0,
                metadata: nil,
                isAutomatic: false
            )
        )
        let first = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        try queue.complete(first, resolution: .applied, completedAt: t0.addingTimeInterval(1))

        // Exact retry without metadata is deduplicated.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "spec.md",
                revision: rev,
                requestedAt: t0.addingTimeInterval(2),
                metadata: nil,
                isAutomatic: false
            )
        )

        // Follow-up explicit request adding title enriches post-receipt.
        let titleOnly = ReviewSubmissionMetadata(title: "API Spec v1")
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "spec.md",
                revision: rev,
                requestedAt: t0.addingTimeInterval(3),
                metadata: titleOnly,
                isAutomatic: false
            )
        )
        let second = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        XCTAssertEqual(second.metadata, titleOnly)
        try queue.complete(second, resolution: .applied, completedAt: t0.addingTimeInterval(4))

        // Retries of nil or already-acknowledged title are deduplicated.
        XCTAssertFalse(
            try queue.submit(library: library, path: "spec.md", revision: rev, requestedAt: t0.addingTimeInterval(5))
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "spec.md",
                revision: rev,
                requestedAt: t0.addingTimeInterval(6),
                metadata: titleOnly,
                isAutomatic: false
            )
        )

        // Second incremental enrichment adds message and Codex session.
        let codexSession = ReviewSessionReference(provider: "codex", id: uuid)
        let messageAndSession = ReviewSubmissionMetadata(
            message: "Ready for architecture review.",
            session: codexSession
        )
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "spec.md",
                revision: rev,
                requestedAt: t0.addingTimeInterval(7),
                metadata: messageAndSession,
                isAutomatic: false
            )
        )

        // While the second enrichment is pending, retrying the already-acknowledged title is a no-op.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "spec.md",
                revision: rev,
                requestedAt: t0.addingTimeInterval(8),
                metadata: titleOnly,
                isAutomatic: false
            )
        )

        let third = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        try queue.complete(third, resolution: .applied, completedAt: t0.addingTimeInterval(9))

        // Retries of any previously acknowledged subset, combined metadata or nil are deduped.
        let redundantPayloads: [ReviewSubmissionMetadata?] = [
            nil,
            titleOnly,
            messageAndSession,
            ReviewSubmissionMetadata(
                title: "API Spec v1",
                message: "Ready for architecture review.",
                session: codexSession
            )
        ]
        for redundant in redundantPayloads {
            XCTAssertFalse(
                try queue.submit(
                    library: library,
                    path: "spec.md",
                    revision: rev,
                    requestedAt: t0.addingTimeInterval(10),
                    metadata: redundant,
                    isAutomatic: false
                ),
                "Redundant retry should be deduplicated: \(String(describing: redundant))"
            )
        }
    }

    func testEnrichmentRacingCompletePreservesUpdateForAppliedAndStale() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueCompleteRace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Repo",
            rootPath: workspace.appendingPathComponent("Repo").path
        )
        let queue = MCPReviewQueue(stateURL: stateURL)
        let revApplied = sha256("# Race Applied\n")
        let revStale = sha256("# Race Stale\n")
        let t0 = Date(timeIntervalSince1970: 1_750_000_400)

        let enrichedMeta = ReviewSubmissionMetadata(title: "Enriched Title", message: "Enriched Note")

        // 1. Auto request captured -> explicit enrichment arrives -> complete(auto) must NOT delete pending enrichment.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "race-applied.md",
                revision: revApplied,
                requestedAt: t0,
                isAutomatic: true
            )
        )
        let capturedAuto = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "race-applied.md" }
        )

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "race-applied.md",
                revision: revApplied,
                requestedAt: t0,
                metadata: enrichedMeta,
                isAutomatic: false
            )
        )

        try queue.complete(capturedAuto, resolution: .applied, completedAt: t0.addingTimeInterval(1))
        XCTAssertTrue(queue.hasAcknowledged(libraryID: library.id, path: "race-applied.md", revision: revApplied))
        let receiptData = try Data(
            contentsOf: queue.acknowledgedDirectoryURL.appendingPathComponent("\(capturedAuto.id).json")
        )
        let receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: receiptData) as? [String: Any])
        XCTAssertEqual(receipt["is_automatic"] as? Bool, true, "The receipt must record the captured request.")

        let remainingAfterAutoComplete = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(remainingAfterAutoComplete.count, 1, "Enriched pending entry must survive racing complete().")
        let remainingRequest = try XCTUnwrap(remainingAfterAutoComplete.first)
        XCTAssertFalse(remainingRequest.isAutomatic)
        XCTAssertEqual(remainingRequest.metadata, enrichedMeta)

        try queue.complete(
            remainingRequest,
            resolution: .applied,
            completedAt: t0.addingTimeInterval(2)
        )
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: library.id).isEmpty)
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "race-applied.md",
                revision: revApplied,
                requestedAt: t0.addingTimeInterval(3),
                metadata: enrichedMeta,
                isAutomatic: false
            )
        )

        // 2. Explicit request captured -> enriched -> stale completion of stale capture must NOT delete enriched pending.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "race-stale.md",
                revision: revStale,
                requestedAt: t0,
                metadata: nil,
                isAutomatic: false
            )
        )
        let capturedStale = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "race-stale.md" }
        )
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "race-stale.md",
                revision: revStale,
                requestedAt: t0,
                metadata: enrichedMeta,
                isAutomatic: false
            )
        )

        try queue.complete(capturedStale, resolution: .stale, completedAt: t0.addingTimeInterval(1))
        let survivingStaleRace = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(survivingStaleRace.count, 1)
        let survivingRequest = try XCTUnwrap(survivingStaleRace.first)
        XCTAssertEqual(survivingRequest.metadata, enrichedMeta)

        // Completing the current snapshot as stale cleans pending without poisoning acknowledged.
        try queue.complete(survivingRequest, resolution: .stale, completedAt: t0.addingTimeInterval(2))
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: library.id).isEmpty)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: library.id, path: "race-stale.md", revision: revStale))
    }

    func testPriorReceiptDoesNotSuppressGenuineLaterWriteReturningToSameHash() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueRevertSameHash")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Repo", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Repo",
            rootPath: libRoot.path
        )
        let queue = MCPReviewQueue(stateURL: stateURL)
        let textA = "# Version A\n"
        let textB = "# Version B\n"
        let revA = sha256(textA)
        let t0 = Date(timeIntervalSince1970: 1_750_000_500)
        let meta = ReviewSubmissionMetadata(title: "Version A Review")

        _ = try writeUTF8(textA, to: "doc.md", in: libRoot)

        // First lifecycle: automatic write -> applied -> explicit review -> applied.
        XCTAssertTrue(
            try queue.submit(library: library, path: "doc.md", revision: revA, requestedAt: t0, isAutomatic: true)
        )
        try queue.complete(
            try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first),
            resolution: .applied,
            completedAt: t0.addingTimeInterval(1)
        )
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "doc.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(2),
                metadata: meta,
                isAutomatic: false
            )
        )
        try queue.complete(
            try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first),
            resolution: .applied,
            completedAt: t0.addingTimeInterval(3)
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "doc.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(4),
                metadata: meta,
                isAutomatic: false
            )
        )

        // Failed reauthorize on an automatic write must not clear the prior receipt or enqueue.
        enum TestReauthError: Error { case denied }
        XCTAssertThrowsError(
            try queue.submit(
                library: library,
                path: "doc.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(5),
                isAutomatic: true
            ) {
                throw TestReauthError.denied
            }
        ) { error in
            XCTAssertEqual(error as? TestReauthError, .denied)
        }
        XCTAssertTrue(queue.hasAcknowledged(libraryID: library.id, path: "doc.md", revision: revA))
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: library.id).isEmpty)

        // Genuine later content-changing write returning A -> B -> A on disk must NOT be suppressed
        // by the prior generation's receipt and must not inherit old-generation metadata.
        _ = try writeUTF8(textB, to: "doc.md", in: libRoot)
        _ = try writeUTF8(textA, to: "doc.md", in: libRoot)

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "doc.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(10),
                isAutomatic: true
            )
        )
        let revertedPending = try queue.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(revertedPending.count, 1)
        let revertedRequest = try XCTUnwrap(revertedPending.first)
        XCTAssertTrue(revertedRequest.isAutomatic)
        XCTAssertNil(revertedRequest.metadata)

        try queue.complete(revertedRequest, resolution: .applied, completedAt: t0.addingTimeInterval(11))

        // Follow-up explicit request_review for the newly-reverted write enriches cleanly too.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "doc.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(12),
                metadata: meta,
                isAutomatic: false
            )
        )
    }

    func testReviewedReceiptProtectsDedupSemanticsOnRetriesAndConcurrentAutoExplicit() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueReviewedRetries")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let library = LibraryRecord(
            displayName: "Repo",
            rootPath: workspace.appendingPathComponent("Repo").path
        )
        let queue = MCPReviewQueue(stateURL: stateURL)
        let rev1 = sha256("# Reviewed Explicit\n")
        let rev2 = sha256("# Reviewed Auto\n")
        let t0 = Date(timeIntervalSince1970: 1_750_000_600)
        let meta = ReviewSubmissionMetadata(title: "Final Plan", message: "All checks passed.")

        // Explicit request completed as alreadyReviewed deduplicates retries.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "reviewed-explicit.md",
                revision: rev1,
                requestedAt: t0,
                metadata: meta,
                isAutomatic: false
            )
        )
        try queue.complete(
            try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first),
            resolution: .alreadyReviewed,
            completedAt: t0.addingTimeInterval(1)
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "reviewed-explicit.md",
                revision: rev1,
                requestedAt: t0.addingTimeInterval(2),
                metadata: nil,
                isAutomatic: false
            )
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "reviewed-explicit.md",
                revision: rev1,
                requestedAt: t0.addingTimeInterval(3),
                metadata: ReviewSubmissionMetadata(title: "Final Plan"),
                isAutomatic: false
            )
        )

        // Automatic write completed as alreadyReviewed allows one explicit enrichment, then deduplicates retries.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "reviewed-auto.md",
                revision: rev2,
                requestedAt: t0,
                isAutomatic: true
            )
        )
        try queue.complete(
            try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first),
            resolution: .alreadyReviewed,
            completedAt: t0.addingTimeInterval(1)
        )
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "reviewed-auto.md",
                revision: rev2,
                requestedAt: t0.addingTimeInterval(2),
                metadata: meta,
                isAutomatic: false
            )
        )
        try queue.complete(
            try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first),
            resolution: .alreadyReviewed,
            completedAt: t0.addingTimeInterval(3)
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "reviewed-auto.md",
                revision: rev2,
                requestedAt: t0.addingTimeInterval(4),
                metadata: meta,
                isAutomatic: false
            )
        )

        // Concurrent automatic write + explicit request_review always converges to explicit + metadata.
        for iteration in 0..<8 {
            let path = "concurrent-\(iteration).md"
            let rev = sha256("# Concurrent \(iteration)\n")
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    let q = MCPReviewQueue(stateURL: stateURL)
                    return try q.submit(
                        library: library,
                        path: path,
                        revision: rev,
                        requestedAt: t0,
                        metadata: nil,
                        isAutomatic: true
                    )
                }
                group.addTask {
                    let q = MCPReviewQueue(stateURL: stateURL)
                    return try q.submit(
                        library: library,
                        path: path,
                        revision: rev,
                        requestedAt: t0,
                        metadata: meta,
                        isAutomatic: false
                    )
                }
                for try await _ in group {}
            }

            let matching = try queue.pendingRequests(forLibraryID: library.id).filter { $0.path == path }
            XCTAssertEqual(matching.count, 1)
            let matchingRequest = try XCTUnwrap(matching.first)
            XCTAssertFalse(matchingRequest.isAutomatic)
            XCTAssertEqual(matchingRequest.metadata, meta)
        }
    }

    // MARK: - PR #9 Regression Tests (File Generation, Attempt Identity, Explicit-First, Session Provider)

    func testExplicitRequestReviewDeliveredAfterDiskRevertDeletionAndPathReuseWithReviewStore() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueGenerationLifecycle")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let reviewDir = workspace.appendingPathComponent("Review", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let docPath = "docs/plan.md"
        let docID = DocumentID(libraryID: library.id, relativePath: docPath)
        let textA = "# Migration Plan\n\nContent A.\n"
        let textB = "# Migration Plan\n\nContent B.\n"
        let revA = sha256(textA)
        let revB = sha256(textB)
        let meta1 = ReviewSubmissionMetadata(title: "Plan Gen 1", agent: "Codex")
        let t0 = Date(timeIntervalSince1970: 1_750_001_000)

        let queue = MCPReviewQueue(stateURL: stateURL)
        let store = try ReviewInboxStore(storageDirectoryURL: reviewDir)

        func drainToStore(at time: Date) async throws -> ReviewRequestApplicationOutcome {
            let pending = try queue.pendingRequests(forLibraryID: library.id)
            XCTAssertEqual(pending.count, 1)
            let req = try XCTUnwrap(pending.first)
            XCTAssertEqual(MCPReviewQueue.validateOnDisk(req, in: library), .matchesCurrentDisk)
            let outcome = try await store.applyReviewRequest(
                documentID: req.documentID,
                expectedRevision: req.revision,
                at: req.requestedAt,
                metadata: req.metadata,
                isAutomatic: req.isAutomatic
            )
            switch outcome {
            case .requested, .alreadyRequested:
                try queue.complete(req, resolution: .applied, completedAt: time)
            case .alreadyReviewed:
                try queue.complete(req, resolution: .alreadyReviewed, completedAt: time)
            case .rejected:
                XCTFail("Unexpected store rejection: \(outcome)")
            }
            return outcome
        }

        // Initial generation (Gen 1): write A, baseline, explicit request_review, apply, mark reviewed.
        let docURL = try writeUTF8(textA, to: docPath, in: libRoot)
        func reconcile(_ revision: String, after seconds: TimeInterval) async throws {
            _ = try await store.reconcile(
                ReviewLibrarySnapshot(
                    libraryID: library.id,
                    documents: [ReviewSnapshotDocument(id: docID, title: "plan", contentRevision: revision)],
                    capturedAt: t0.addingTimeInterval(seconds)
                )
            )
        }
        try await reconcile(revA, after: 0)

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(1),
                metadata: meta1,
                isAutomatic: false
            )
        )
        // True retry while pending deduplicates with created == false and single pending item.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(2),
                metadata: meta1,
                isAutomatic: false
            )
        )
        guard case .requested(let gen1State) = try await drainToStore(at: t0.addingTimeInterval(3)) else {
            return XCTFail("Expected .requested for Gen 1.")
        }
        XCTAssertEqual(gen1State.status, .unread)
        XCTAssertEqual(gen1State.submissionMetadata, meta1)
        let gen1Review = try await store.markReviewed(
            documentID: docID,
            expectedRevision: revA,
            at: t0.addingTimeInterval(4)
        )
        XCTAssertTrue(gen1Review.isApplied)

        // True retries on unchanged Gen 1 (including across restart) return false without queueing.
        let restartedQueue1 = MCPReviewQueue(stateURL: stateURL)
        XCTAssertFalse(
            try restartedQueue1.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(5),
                metadata: meta1,
                isAutomatic: false
            )
        )
        XCTAssertFalse(
            try restartedQueue1.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(6),
                metadata: nil,
                isAutomatic: false
            )
        )
        XCTAssertTrue(try restartedQueue1.pendingRequests(forLibraryID: library.id).isEmpty)

        // 1. A -> B -> A via atomic write on disk: fresh explicit request_review(A) MUST NOT be lost,
        // and must NOT inherit Gen 1 metadata when submitted with nil metadata.
        _ = try writeUTF8(textB, to: docPath, in: libRoot)
        try await reconcile(revB, after: 10)
        _ = try writeUTF8(textA, to: docPath, in: libRoot)
        try await reconcile(revA, after: 11)

        XCTAssertTrue(
            try restartedQueue1.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(12),
                metadata: nil,
                isAutomatic: false
            )
        )
        let gen2Pending = try restartedQueue1.pendingRequests(forLibraryID: library.id)
        XCTAssertEqual(gen2Pending.count, 1)
        let gen2Request = try XCTUnwrap(gen2Pending.first)
        XCTAssertNil(gen2Request.metadata, "New generation must not mix old-generation metadata.")
        // True retry on Gen 2 while pending returns false.
        XCTAssertFalse(
            try restartedQueue1.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(13),
                metadata: nil,
                isAutomatic: false
            )
        )
        guard case .requested(let gen2State) = try await drainToStore(at: t0.addingTimeInterval(14)) else {
            return XCTFail("Expected .requested after A -> B -> A atomic revert.")
        }
        XCTAssertEqual(gen2State.status, .unread)
        XCTAssertNil(gen2State.submissionMetadata)
        let gen2Review = try await store.markReviewed(
            documentID: docID,
            expectedRevision: revA,
            at: t0.addingTimeInterval(15)
        )
        XCTAssertTrue(gen2Review.isApplied)
        XCTAssertFalse(
            try MCPReviewQueue(stateURL: stateURL).submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(16),
                metadata: nil,
                isAutomatic: false
            )
        )

        // 2. A -> B -> A via in-place overwrite (truncating the open handle preserves the inode) still changes generation.
        try overwriteInPlace(textB, at: docURL)
        try await reconcile(revB, after: 20)
        try overwriteInPlace(textA, at: docURL)
        try await reconcile(revA, after: 21)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(22),
                metadata: meta1,
                isAutomatic: false
            )
        )
        guard case .requested(let gen3State) = try await drainToStore(at: t0.addingTimeInterval(23)) else {
            return XCTFail("Expected .requested after in-place A -> B -> A overwrite.")
        }
        XCTAssertEqual(gen3State.status, .unread)
        XCTAssertEqual(gen3State.submissionMetadata, meta1)
        let gen3Review = try await store.markReviewed(
            documentID: docID,
            expectedRevision: revA,
            at: t0.addingTimeInterval(24)
        )
        XCTAssertTrue(gen3Review.isApplied)
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(25),
                metadata: meta1,
                isAutomatic: false
            )
        )

        // 3. Deletion + recreation with identical contents A.
        try FileManager.default.removeItem(at: docURL)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: library.id, documents: [], capturedAt: t0.addingTimeInterval(30))
        )
        _ = try writeUTF8(textA, to: docPath, in: libRoot)
        try await reconcile(revA, after: 31)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(32),
                metadata: meta1,
                isAutomatic: false
            )
        )
        guard case .requested(let gen4State) = try await drainToStore(at: t0.addingTimeInterval(33)) else {
            return XCTFail("Expected .requested after deletion and recreation with identical bytes.")
        }
        XCTAssertEqual(gen4State.status, .unread)
        let gen4Review = try await store.markReviewed(
            documentID: docID,
            expectedRevision: revA,
            at: t0.addingTimeInterval(34)
        )
        XCTAssertTrue(gen4Review.isApplied)

        // 4. Old path reused by moving another file with identical bytes into `docPath`.
        let stagedURL = try writeUTF8(textA, to: "docs/staged-copy.md", in: libRoot)
        try FileManager.default.removeItem(at: docURL)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: library.id, documents: [], capturedAt: t0.addingTimeInterval(40))
        )
        try FileManager.default.moveItem(at: stagedURL, to: docURL)
        try await reconcile(revA, after: 41)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: docPath,
                revision: revA,
                requestedAt: t0.addingTimeInterval(42),
                metadata: meta1,
                isAutomatic: false
            )
        )
        guard case .requested(let gen5State) = try await drainToStore(at: t0.addingTimeInterval(43)) else {
            return XCTFail("Expected .requested when an old path is reused with identical bytes.")
        }
        XCTAssertEqual(gen5State.status, .unread)

        // 5. Pending request from an older generation is replaced cleanly without mixing metadata
        // when a new generation arrives before the old pending request is drained.
        _ = try writeUTF8(textA, to: "docs/pending-gen.md", in: libRoot)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "docs/pending-gen.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(51),
                metadata: meta1,
                isAutomatic: false
            )
        )
        let pendingOldGen = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "docs/pending-gen.md" }
        )
        XCTAssertNotNil(pendingOldGen.fileGeneration)
        _ = try writeUTF8(textB, to: "docs/pending-gen.md", in: libRoot)
        _ = try writeUTF8(textA, to: "docs/pending-gen.md", in: libRoot)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "docs/pending-gen.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(51),
                metadata: nil,
                isAutomatic: false
            )
        )
        let pendingNewGen = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "docs/pending-gen.md" }
        )
        XCTAssertNotNil(pendingNewGen.fileGeneration)
        XCTAssertNotEqual(pendingNewGen.fileGeneration, pendingOldGen.fileGeneration)
        XCTAssertNil(pendingNewGen.metadata, "Fresh pending generation must not inherit prior pending metadata.")
    }

    func testStaleCompletionInSameSecondDoesNotDeleteIdenticalFreshResubmission() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueSameSecondAttempt")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let library = LibraryRecord(displayName: "Repo", rootPath: libRoot.path)
        let queue = MCPReviewQueue(stateURL: stateURL)
        let textA = "# Same Second\n\nBody.\n"
        let textB = "# Same Second\n\nIntermediate.\n"
        let revA = sha256(textA)
        let meta = ReviewSubmissionMetadata(title: "Identical Title", message: "Identical Message")
        // Two sub-second timestamps in the exact same ISO-8601 whole second.
        let t0 = Date(timeIntervalSince1970: 1_750_002_000.100)
        let t0SameSecond = Date(timeIntervalSince1970: 1_750_002_000.400)

        func pending(_ path: String, line: UInt = #line) throws -> MCPReviewRequest {
            try XCTUnwrap(queue.pendingRequests(forLibraryID: library.id).first { $0.path == path }, line: line)
        }

        // 1. Same-second stale completion race with identical metadata (no disk generation change).
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "same-second.md",
                revision: revA,
                requestedAt: t0,
                metadata: meta,
                isAutomatic: false
            )
        )
        let capturedFirst = try pending("same-second.md")
        XCTAssertNotNil(capturedFirst.attemptID)

        // Consumer B resolves the first attempt as `.stale`, then a fresh identical resubmission
        // arrives within the same second.
        try queue.complete(capturedFirst, resolution: .stale, completedAt: t0SameSecond)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "same-second.md",
                revision: revA,
                requestedAt: t0SameSecond,
                metadata: meta,
                isAutomatic: false
            )
        )
        let freshSecond = try pending("same-second.md")
        XCTAssertNotEqual(freshSecond.attemptID, capturedFirst.attemptID)

        // True retry of freshSecond stays idempotent and preserves attemptID.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "same-second.md",
                revision: revA,
                requestedAt: t0SameSecond,
                metadata: meta,
                isAutomatic: false
            )
        )
        let afterRetry = try pending("same-second.md")
        XCTAssertEqual(afterRetry.attemptID, freshSecond.attemptID)

        // Consumer A's late stale completion of capturedFirst MUST NOT delete freshSecond.
        try queue.complete(capturedFirst, resolution: .stale, completedAt: t0SameSecond)
        let survivingAfterStale = try queue.pendingRequests(forLibraryID: library.id)
            .filter { $0.path == "same-second.md" }
        XCTAssertEqual(survivingAfterStale.count, 1)
        let afterStaleRequest = try XCTUnwrap(survivingAfterStale.first)
        XCTAssertEqual(afterStaleRequest.attemptID, freshSecond.attemptID)

        // Completing the current attempt removes it cleanly.
        try queue.complete(freshSecond, resolution: .applied, completedAt: t0SameSecond)
        XCTAssertTrue(
            try queue.pendingRequests(forLibraryID: library.id)
                .filter { $0.path == "same-second.md" }
                .isEmpty
        )

        // 2. Same-second new-generation resubmission with identical metadata survives late `.applied`
        // and `.stale` completions of the older generation without polluting `acknowledged/`.
        _ = try writeUTF8(textA, to: "gen-race.md", in: libRoot)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "gen-race.md",
                revision: revA,
                requestedAt: t0,
                metadata: meta,
                isAutomatic: false
            )
        )
        let gen1Captured = try pending("gen-race.md")

        _ = try writeUTF8(textB, to: "gen-race.md", in: libRoot)
        _ = try writeUTF8(textA, to: "gen-race.md", in: libRoot)
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "gen-race.md",
                revision: revA,
                requestedAt: t0SameSecond,
                metadata: meta,
                isAutomatic: false
            )
        )
        let gen2Pending = try pending("gen-race.md")
        XCTAssertNotNil(gen1Captured.fileGeneration)
        XCTAssertNotNil(gen2Pending.fileGeneration)
        XCTAssertNotEqual(gen2Pending.attemptID, gen1Captured.attemptID)
        XCTAssertNotEqual(gen2Pending.fileGeneration, gen1Captured.fileGeneration)

        try queue.complete(gen1Captured, resolution: .applied, completedAt: t0SameSecond)
        try queue.complete(gen1Captured, resolution: .stale, completedAt: t0SameSecond)

        let survivingGen2 = try queue.pendingRequests(forLibraryID: library.id)
            .filter { $0.path == "gen-race.md" }
        XCTAssertEqual(survivingGen2.count, 1)
        let survivingGen2Request = try XCTUnwrap(survivingGen2.first)
        XCTAssertEqual(survivingGen2Request.attemptID, gen2Pending.attemptID)
        XCTAssertFalse(
            queue.hasAcknowledged(libraryID: library.id, path: "gen-race.md", revision: revA),
            "Obsolete-generation late completion must not pollute acknowledged receipts."
        )

        try queue.complete(gen2Pending, resolution: .applied, completedAt: t0SameSecond)
        XCTAssertTrue(queue.hasAcknowledged(libraryID: library.id, path: "gen-race.md", revision: revA))
    }

    func testExplicitFirstThenLateAutoPreservesExplicitFieldsAndReceiptWithoutDowngrade() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueExplicitThenAuto")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")

        let library = LibraryRecord(displayName: "Repo", rootPath: libRoot.path)
        let queue = MCPReviewQueue(stateURL: stateURL)
        let t0 = Date(timeIntervalSince1970: 1_750_003_000)
        let uuid1 = "11111111-2222-3333-4444-555555555555"
        let uuid2 = "66666666-7777-8888-9999-000000000000"

        // 1. Explicit pending first -> late auto fills ONLY missing context, never overwrites explicit fields.
        let pendingText = "# Explicit Pending\n"
        let pendingRev = sha256(pendingText)
        _ = try writeUTF8(pendingText, to: "pending-first.md", in: libRoot)

        let explicitPendingMeta = ReviewSubmissionMetadata(
            title: "Explicit Title",
            message: "Explicit Message"
        )
        let lateAutoMeta = ReviewSubmissionMetadata(
            title: "Auto Title Should Lose",
            message: "Auto Message Should Lose",
            agent: "Codex",
            session: ReviewSessionReference(provider: "codex", id: uuid1)
        )

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "pending-first.md",
                revision: pendingRev,
                requestedAt: t0,
                metadata: explicitPendingMeta,
                isAutomatic: false
            )
        )
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "pending-first.md",
                revision: pendingRev,
                requestedAt: t0.addingTimeInterval(1),
                metadata: lateAutoMeta,
                isAutomatic: true
            )
        )
        let mergedPending = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "pending-first.md" }
        )
        XCTAssertFalse(mergedPending.isAutomatic, "Late auto must never downgrade explicit pending request.")
        XCTAssertEqual(mergedPending.metadata?.title, "Explicit Title")
        XCTAssertEqual(mergedPending.metadata?.message, "Explicit Message")
        XCTAssertEqual(mergedPending.metadata?.agent, "Codex")
        XCTAssertEqual(mergedPending.metadata?.session, ReviewSessionReference(provider: "codex", id: uuid1))

        // Another late auto with conflicting title/agent/session is a no-op once explicit + context exist.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "pending-first.md",
                revision: pendingRev,
                requestedAt: t0.addingTimeInterval(2),
                metadata: ReviewSubmissionMetadata(
                    title: "Another Auto Title",
                    agent: "Other Agent",
                    session: ReviewSessionReference(provider: "claude-code", id: uuid2)
                ),
                isAutomatic: true
            )
        )
        let pendingAfterConflict = try queue.pendingRequests(forLibraryID: library.id)
            .filter { $0.path == "pending-first.md" }
        XCTAssertEqual(pendingAfterConflict, [mergedPending])

        // 2. Explicit already acknowledged as `.applied` -> late auto on SAME generation preserves
        // explicit applied receipt, preserves explicit fingerprints, and forwards only missing fields.
        let ackedText = "# Explicit Acknowledged\n"
        let ackedRev = sha256(ackedText)
        _ = try writeUTF8(ackedText, to: "acked-first.md", in: libRoot)

        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0,
                metadata: explicitPendingMeta,
                isAutomatic: false
            )
        )
        let explicitAckedReq = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "acked-first.md" }
        )
        try queue.complete(explicitAckedReq, resolution: .applied, completedAt: t0.addingTimeInterval(1))

        // Late auto carrying only overlapping fields or nil is deduplicated without touching the receipt.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0.addingTimeInterval(2),
                metadata: nil,
                isAutomatic: true
            )
        )
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0.addingTimeInterval(2),
                metadata: ReviewSubmissionMetadata(title: "Auto Title", message: "Auto Message"),
                isAutomatic: true
            )
        )

        // Late auto adding missing `agent` + `session` forwards ONLY those missing fields.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0.addingTimeInterval(3),
                metadata: lateAutoMeta,
                isAutomatic: true
            )
        )
        let lateAutoPending = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "acked-first.md" }
        )
        XCTAssertTrue(lateAutoPending.isAutomatic)
        XCTAssertNil(lateAutoPending.metadata?.title, "Late auto must not forward fields explicit already owns.")
        XCTAssertNil(lateAutoPending.metadata?.message, "Late auto must not forward fields explicit already owns.")
        XCTAssertEqual(lateAutoPending.metadata?.agent, "Codex")
        XCTAssertEqual(lateAutoPending.metadata?.session, ReviewSessionReference(provider: "codex", id: uuid1))

        try queue.complete(lateAutoPending, resolution: .applied, completedAt: t0.addingTimeInterval(4))

        // Verify the merged receipt across restart: still explicit (`isAutomatic == false`), still has
        // explicit title/message fingerprints, and now also deduplicates the late auto's agent/session.
        let reloaded = MCPReviewQueue(stateURL: stateURL)
        XCTAssertFalse(
            try reloaded.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0.addingTimeInterval(5),
                metadata: nil,
                isAutomatic: false
            ),
            "Explicit applied receipt must not have been downgraded to automatic."
        )
        XCTAssertFalse(
            try reloaded.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0.addingTimeInterval(6),
                metadata: explicitPendingMeta,
                isAutomatic: false
            ),
            "Explicit metadata fingerprints must not have been lost or overwritten by late auto."
        )
        XCTAssertFalse(
            try reloaded.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0.addingTimeInterval(7),
                metadata: lateAutoMeta,
                isAutomatic: true
            )
        )
        // A genuinely new explicit title still enriches cleanly.
        XCTAssertTrue(
            try reloaded.submit(
                library: library,
                path: "acked-first.md",
                revision: ackedRev,
                requestedAt: t0.addingTimeInterval(8),
                metadata: ReviewSubmissionMetadata(title: "Revised Explicit Title"),
                isAutomatic: false
            )
        )
    }

    func testMetadataOnlyTouchesStayIdempotentAndPreserveExplicitMetadata() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueMetadataOnlyTouches")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")

        let library = LibraryRecord(displayName: "Repo", rootPath: libRoot.path)
        let queue = MCPReviewQueue(stateURL: stateURL)
        let text = "# Rollout Plan\n\nContent unchanged across metadata touches.\n"
        let rev = sha256(text)
        let docURL = try writeUTF8(text, to: "docs/plan.md", in: libRoot)
        let t0 = Date(timeIntervalSince1970: 1_750_005_000)

        let explicitMeta = ReviewSubmissionMetadata(
            title: "Explicit Plan Title",
            message: "Explicit review instructions."
        )
        let conflictingAutoMeta = ReviewSubmissionMetadata(
            title: "Late Auto Title Should Not Overwrite",
            message: "Late Auto Message Should Not Overwrite",
            agent: "Codex"
        )

        func applyMetadataOnlyMutations(to url: URL, tagValue: String, timestamp: Date) throws {
            try FileManager.default.setAttributes(
                [
                    .modificationDate: timestamp,
                    .creationDate: timestamp
                ],
                ofItemAtPath: url.path
            )
            XCTAssertEqual(Darwin.chmod(url.path, 0o600), 0)
            XCTAssertEqual(Darwin.chmod(url.path, 0o644), 0)
            let tagData = Data(tagValue.utf8)
            let xattrStatus = tagData.withUnsafeBytes { rawBuffer -> Int32 in
                Darwin.setxattr(
                    url.path,
                    "com.apple.metadata:_kMDItemUserTags",
                    rawBuffer.baseAddress,
                    rawBuffer.count,
                    0,
                    0
                )
            }
            XCTAssertEqual(xattrStatus, 0)
        }

        // 1. Submit explicit request, then perform touch (including backdated creation/mtime),
        // chmod, and Finder tag xattr mutations without changing bytes.
        let initial = try queue.submitVerified(
            library: library,
            path: "docs/plan.md",
            expectedRevision: rev,
            requestedAt: t0,
            metadata: explicitMeta,
            isAutomatic: false
        ) { library }
        XCTAssertTrue(initial.created)

        let pendingBeforeTouch = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        XCTAssertNotNil(pendingBeforeTouch.fileGeneration)

        try applyMetadataOnlyMutations(
            to: docURL,
            tagValue: "Blue\n",
            timestamp: Date(timeIntervalSince1970: 1_577_836_800)
        )

        // Pending request remains valid on disk and deduplicates exact retries.
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(pendingBeforeTouch, in: library), .matchesCurrentDisk)
        let retryAfterTouch = try queue.submitVerified(
            library: library,
            path: "docs/plan.md",
            expectedRevision: rev,
            requestedAt: t0.addingTimeInterval(1),
            metadata: explicitMeta,
            isAutomatic: false
        ) { library }
        XCTAssertFalse(retryAfterTouch.created, "Metadata-only changes must not trigger duplicate created:true.")
        let pendingAfterRetry = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        XCTAssertEqual(pendingAfterRetry.attemptID, pendingBeforeTouch.attemptID)
        XCTAssertEqual(pendingAfterRetry.fileGeneration, pendingBeforeTouch.fileGeneration)

        // Late automatic submission after touch/chmod/tags must NOT discard explicit pending metadata;
        // it may only fill genuinely missing context (`agent`).
        let lateAutoPending = try queue.submitVerified(
            library: library,
            path: "docs/plan.md",
            expectedRevision: rev,
            requestedAt: t0.addingTimeInterval(2),
            metadata: conflictingAutoMeta,
            isAutomatic: true
        ) { library }
        XCTAssertTrue(lateAutoPending.created)
        let mergedPending = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        XCTAssertFalse(mergedPending.isAutomatic)
        XCTAssertEqual(mergedPending.fileGeneration, pendingBeforeTouch.fileGeneration)
        XCTAssertEqual(mergedPending.metadata?.title, "Explicit Plan Title")
        XCTAssertEqual(mergedPending.metadata?.message, "Explicit review instructions.")
        XCTAssertEqual(mergedPending.metadata?.agent, "Codex")

        // 2. Acknowledge explicit request, apply another round of metadata-only mutations, and
        // confirm retries and late automatic writes stay idempotent without discarding receipt metadata.
        try queue.complete(mergedPending, resolution: .applied, completedAt: t0.addingTimeInterval(3))
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: library.id).isEmpty)

        try applyMetadataOnlyMutations(
            to: docURL,
            tagValue: "Green\n",
            timestamp: Date(timeIntervalSince1970: 1_760_000_000)
        )

        let postAckExplicitRetry = try queue.submitVerified(
            library: library,
            path: "docs/plan.md",
            expectedRevision: rev,
            requestedAt: t0.addingTimeInterval(4),
            metadata: explicitMeta,
            isAutomatic: false
        ) { library }
        XCTAssertFalse(postAckExplicitRetry.created)

        let postAckLateAuto = try queue.submitVerified(
            library: library,
            path: "docs/plan.md",
            expectedRevision: rev,
            requestedAt: t0.addingTimeInterval(5),
            metadata: conflictingAutoMeta,
            isAutomatic: true
        ) { library }
        XCTAssertFalse(
            postAckLateAuto.created,
            "Late auto after metadata-only touches must not discard or bypass acknowledged explicit receipt."
        )
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: library.id).isEmpty)
    }

    func testVerifiedSubmitNeverStoresGenerationOfFileSwappedInAfterOpen() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueVerifiedSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let queue = MCPReviewQueue(stateURL: workspace.appendingPathComponent("AppSupport/state.json"))

        // The replacement has identical bytes, so only its file generation can tell the files apart.
        let text = "# Plan\n\nSame bytes.\n"
        let revision = sha256(text)
        try writeUTF8(text, to: "plan.md", in: libRoot)
        try writeUTF8(text, to: "replacement.md", in: workspace)
        let documentPath = libRoot.appendingPathComponent("plan.md").path
        let replacementPath = workspace.appendingPathComponent("replacement.md").path

        let renameResults = OSAllocatedUnfairLock(initialState: [Int32]())
        let hooks = PinnedFileAccess.TestHooks(afterOpenFile: { _ in
            renameResults.withLock { results in
                guard results.isEmpty else { return }
                results.append(Darwin.rename(replacementPath, documentPath))
            }
        })

        do {
            _ = try queue.submitVerified(
                library: library,
                path: "plan.md",
                expectedRevision: revision,
                hooks: hooks
            ) { library }
            let request = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
            XCTAssertEqual(
                MCPReviewQueue.validateOnDisk(request, in: library),
                .stale(currentDiskRevision: revision),
                "The queued generation must come from the opened file, not its replacement."
            )
        } catch let error as MCPReadError {
            // Refusing the submission is also safe, provided nothing was queued.
            XCTAssertEqual(error, .unreadableDocument(path: "plan.md"))
            XCTAssertTrue(try queue.pendingRequests(forLibraryID: library.id).isEmpty)
        }
        XCTAssertEqual(renameResults.withLock { $0 }, [0], "The file must be replaced while its descriptor is open.")
    }

    func testLiveSubmitVerifiesRevisionOnSameFDProtectsPendingAndWarnsOnAutoMismatch() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueVerifiedLiveSubmit")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let secretRootName = "PrivateVaultRoot-7741"
        let libRoot = workspace.appendingPathComponent(secretRootName, isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let stateURL = appSupport.appendingPathComponent("state.json", isDirectory: false)
        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        try PersistenceStore(fileURL: stateURL).save(
            AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id))
        )

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: library.id, automaticReview: true)
        let queue = MCPReviewQueue(stateURL: stateURL)

        let textA = "# Plan\n\nRevision A.\n"
        let textB = "# Plan\n\nRevision B.\n"
        let revA = sha256(textA)
        let revB = sha256(textB)
        let metaA = ReviewSubmissionMetadata(title: "Pending A Title", agent: "Codex")
        let t0 = Date(timeIntervalSince1970: 1_750_006_000)

        // 1. Enqueue verified pending A while A is on disk, then mutate disk to B.
        _ = try writeUTF8(textA, to: "docs/plan.md", in: libRoot)
        let firstA = try queue.submitVerified(
            library: library,
            path: "docs/plan.md",
            expectedRevision: revA,
            requestedAt: t0,
            metadata: metaA,
            isAutomatic: false
        ) { library }
        XCTAssertTrue(firstA.created)
        let pendingA = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        XCTAssertNotNil(pendingA.fileGeneration)

        _ = try writeUTF8(textB, to: "docs/plan.md", in: libRoot)

        // Stale live verified submissions claiming A while B is on disk must throw staleRevision
        // and never replace pending A with B's generation.
        for isAutomatic in [false, true] {
            XCTAssertThrowsError(
                try queue.submitVerified(
                    library: library,
                    path: "docs/plan.md",
                    expectedRevision: revA,
                    requestedAt: t0.addingTimeInterval(1),
                    metadata: ReviewSubmissionMetadata(title: "Stale Overwrite"),
                    isAutomatic: isAutomatic
                ) { library }
            ) { error in
                XCTAssertEqual(
                    error as? MCPReadError,
                    .staleRevision(expectedRevision: revA, actualRevision: revB)
                )
            }
        }

        // Synthetic submit for A while B is on disk must also never attach B's generation to pending A.
        XCTAssertFalse(
            try queue.submit(
                library: library,
                path: "docs/plan.md",
                revision: revA,
                requestedAt: t0.addingTimeInterval(2),
                metadata: metaA,
                isAutomatic: false
            )
        )
        let survivingPendingA = try XCTUnwrap(try queue.pendingRequests(forLibraryID: library.id).first)
        XCTAssertEqual(survivingPendingA.attemptID, pendingA.attemptID)
        XCTAssertEqual(survivingPendingA.fileGeneration, pendingA.fileGeneration)
        XCTAssertEqual(survivingPendingA.metadata, metaA)

        // 2. Live tool handler rejects stale explicit request_review with safe conflict and no path leakage.
        var handler = MCPLiveToolHandler(accessStore: accessStore, reviewQueue: queue)
        do {
            _ = try await handler.requestReview(
                MCPRequestReviewRequest(
                    libraryID: library.id,
                    path: "docs/plan.md",
                    expectedRevision: revA,
                    meta: ReviewSubmissionMetadata(title: "Stale Explicit")
                )
            )
            XCTFail("Expected conflict when disk bytes do not match expected_revision.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .conflict)
            XCTAssertEqual(error.currentRevision, revB)
            XCTAssertFalse(error.message.contains(secretRootName))
        }

        // 3. Committed automatic write whose file is concurrently replaced before queue lock acquisition
        // still returns applied=true at resultingRevision with review_queued=false and review_warning.
        let raceURL = libRoot.appendingPathComponent("docs/race-auto.md", isDirectory: false)
        handler.beforeAutoReviewSubmitForTesting = {
            try? Data(textB.utf8).write(to: raceURL, options: .atomic)
        }
        let writeResponse = try await handler.createDocument(
            MCPCreateDocumentRequest(
                libraryID: library.id,
                path: "docs/race-auto.md",
                content: textA,
                preview: false,
                meta: ReviewSubmissionMetadata(title: "Auto Draft")
            )
        )
        XCTAssertTrue(writeResponse.applied)
        XCTAssertFalse(writeResponse.preview)
        XCTAssertEqual(writeResponse.resultingRevision, revA)
        XCTAssertEqual(writeResponse.reviewQueued, false)
        let warning = try XCTUnwrap(writeResponse.reviewWarning)
        XCTAssertTrue(warning.contains("out of date"))
        XCTAssertFalse(warning.contains("request_review"))
        XCTAssertFalse(warning.contains(revB))
        XCTAssertFalse(warning.contains(secretRootName))

        let pendingRace = try queue.pendingRequests(forLibraryID: library.id)
            .filter { $0.path == "docs/race-auto.md" }
        XCTAssertTrue(
            pendingRace.isEmpty,
            "Stale post-write auto submit must not enqueue A stamped with B's file generation."
        )
    }

    func testMappedGenerationDefersPendingReviewWithoutLosingItsProof() throws {
        let workspace = try makeTempDirectory(prefix: "MCPMappedReview")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Lib")
        let path = "plan.md"
        let text = "# Plan A\n"
        let revision = sha256(text)
        let url = try writeUTF8(text, to: path, in: root)
        let library = LibraryRecord(displayName: "Project", rootPath: root.path)
        let queue = MCPReviewQueue(stateURL: workspace.appendingPathComponent("AppSupport/state.json"))

        let original = try FileHandle(forReadingFrom: url)
        defer { try? original.close() }
        guard let initialCount = PinnedFileAccess.dataWriteGenerationCount(forFD: original.fileDescriptor) else {
            throw XCTSkip("This volume has no observable write generation count.")
        }

        func withMapping(_ body: () throws -> Void) throws {
            let fd = Darwin.open(url.path, O_RDWR)
            guard fd >= 0 else { return XCTFail("Could not open fixture") }
            defer { _ = Darwin.close(fd) }
            XCTAssertNotNil(PinnedFileAccess.dataWriteGenerationCount(forFD: fd))
            let length = text.utf8.count
            let address = Darwin.mmap(nil, length, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
            guard address != MAP_FAILED else { return XCTFail("Could not map fixture") }
            defer { _ = Darwin.munmap(address, length) }
            XCTAssertNil(PinnedFileAccess.dataWriteGenerationCount(forFD: fd))
            try body()
        }

        try queue.submitVerified(library: library, path: path, expectedRevision: revision,
                                 metadata: .init(title: "Original")) { library }
        let request = try XCTUnwrap(queue.pendingRequests().first)
        XCTAssertNotNil(request.fileIdentity)
        XCTAssertNotEqual(request.fileIdentity, request.fileGeneration)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .matchesCurrentDisk)
        try withMapping {
            XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .libraryUnavailable)
            let legacy = MCPReviewRequest(libraryID: library.id, path: path, revision: revision,
                                          attemptID: nil, fileGeneration: request.fileGeneration)
            XCTAssertEqual(MCPReviewQueue.validateOnDisk(legacy, in: library), .libraryUnavailable)
            XCTAssertThrowsError(try queue.submitVerified(library: library, path: path, expectedRevision: revision,
                                                          metadata: .init(title: "New")) { library }) {
                XCTAssertEqual($0 as? DocumentReadError, .unreadableDocument(path: path))
            }
            XCTAssertEqual(try queue.pendingRequests(), [request])
        }
        XCTAssertEqual(try Data(contentsOf: url), Data(text.utf8))
        let restored = try XCTUnwrap(PinnedFileAccess.dataWriteGenerationCount(forFD: original.fileDescriptor))
        // A filesystem that advanced its counter must retain write-revert protection.
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library),
                       restored == initialCount ? .matchesCurrentDisk : .stale(currentDiskRevision: revision))

        let changed = "# Plan B\n"
        try overwriteInPlace(changed, at: url)
        try withMapping {
            XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .stale(currentDiskRevision: sha256(changed)))
        }
        try overwriteInPlace(text, at: url)
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .stale(currentDiskRevision: revision))

        // The same bytes on a different inode are stale even while its counter is hidden.
        try Data(text.utf8).write(to: url, options: .atomic)
        try withMapping {
            XCTAssertEqual(MCPReviewQueue.validateOnDisk(request, in: library), .stale(currentDiskRevision: revision))
        }
    }

    func testWriteCounterReadFailuresPreservePendingRequestsAndReceipts() throws {
        let workspace = try makeTempDirectory(prefix: "MCPGenerationErrors")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Lib")
        let path = "plan.md"
        let url = try writeUTF8("A", to: path, in: root)
        let library = LibraryRecord(displayName: "Project", rootPath: root.path)
        let queue = MCPReviewQueue(stateURL: workspace.appendingPathComponent("AppSupport/state.json"))
        let pinned = try PinnedFileAccess.openPinnedRoot(for: library)
        defer { pinned.close() }
        typealias Hooks = PinnedFileAccess.TestHooks
        func inspect(_ hooks: Hooks) throws -> PinnedFileAccess.FileRevisionIdentity {
            try PinnedFileAccess.inspectFileUnderPinnedRoot(pinnedRoot: pinned, library: library, path: path, hooks: hooks)
        }
        func submit(_ hooks: Hooks, automatic: Bool = false) throws -> Bool {
            let result = try queue.submitVerified(
                library: library, path: path, expectedRevision: sha256("A"),
                metadata: .init(title: automatic ? "Automatic" : "Explicit"),
                isAutomatic: automatic, hooks: hooks, reauthorize: { library }
            )
            return result.created
        }
        func failure(_ code: POSIXErrorCode) -> Hooks {
            Hooks(readGeneration: { () throws(POSIXError) -> UInt32? in throw POSIXError(code) })
        }
        let transient = failure(.EIO)
        let strong = Hooks(readGeneration: { 5 })
        let unsupported = [Hooks(readGeneration: { nil }), failure(.ENOTSUP), failure(.EOPNOTSUPP), failure(.EINVAL)]

        // No failed first read may publish a fallback generation.
        XCTAssertThrowsError(try submit(transient)) {
            XCTAssertEqual($0 as? DocumentReadError, .unreadableDocument(path: path))
        }
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
        let reads = Mutex(0)
        let interrupted = Hooks(readGeneration: { () throws(POSIXError) -> UInt32? in
            let attempt = reads.withLock { count in count += 1; return count }
            if attempt == 1 { throw POSIXError(.EINTR) }
            return 5
        })
        XCTAssertTrue(try submit(interrupted))
        XCTAssertEqual(reads.withLock { $0 }, 3)
        let request = try XCTUnwrap(queue.pendingRequests().first)
        XCTAssertEqual(MCPReviewQueue.validateGeneration(request, inspected: try inspect(strong)), .matchesCurrentDisk)
        let legacy = MCPReviewRequest(libraryID: library.id, path: path, revision: request.revision,
                                      attemptID: nil, fileGeneration: request.fileGeneration)
        XCTAssertEqual(MCPReviewQueue.validateGeneration(legacy, inspected: try inspect(transient)), .libraryUnavailable)
        for hooks in [transient] + unsupported {
            XCTAssertEqual(MCPReviewQueue.validateGeneration(request, inspected: try inspect(hooks)), .libraryUnavailable)
            XCTAssertThrowsError(try submit(hooks, automatic: true))
            XCTAssertEqual(try queue.pendingRequests(), [request])
        }

        try queue.complete(request, resolution: .applied)
        let receipt = queue.acknowledgedDirectoryURL.appendingPathComponent(request.id + ".json")
        let original = try Data(contentsOf: receipt)
        for hooks in [transient] + unsupported {
            XCTAssertThrowsError(try submit(hooks, automatic: true))
            XCTAssertTrue(try queue.pendingRequests().isEmpty)
            XCTAssertEqual(try Data(contentsOf: receipt), original)
        }
        XCTAssertFalse(try submit(strong))

        // A different inode can legitimately have no counter. Absence of
        // the attribute and unsupported syscalls must all use its identity.
        try Data("A".utf8).write(to: url, options: .atomic)
        XCTAssertTrue(try submit(unsupported[0]))
        let replacement = try XCTUnwrap(queue.pendingRequests().first)
        for hooks in unsupported {
            let inspected = try inspect(hooks)
            XCTAssertEqual(MCPReviewQueue.validateGeneration(replacement, inspected: inspected), .matchesCurrentDisk)
            XCTAssertEqual(MCPReviewQueue.validateGeneration(request, inspected: inspected), .stale(currentDiskRevision: request.revision))
            XCTAssertFalse(try submit(hooks))
        }
        try Data("A".utf8).write(to: url, options: .atomic)
        XCTAssertEqual(MCPReviewQueue.validateGeneration(replacement, inspected: try inspect(unsupported[0])),
                       .stale(currentDiskRevision: replacement.revision))
    }

    func testValidateOnDiskRejectsStalePreDeleteAndPreRevertGenerationsWhenBytesMatch() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueValidatePreDrainReplace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")

        let library = LibraryRecord(displayName: "Repo", rootPath: libRoot.path)
        let queue = MCPReviewQueue(stateURL: stateURL)
        let textA = "# Pre-Drain Replacement\n\nIdentical bytes A.\n"
        let textB = "# Pre-Drain Replacement\n\nIntermediate bytes B.\n"
        let revA = sha256(textA)
        let oldMeta = ReviewSubmissionMetadata(title: "Stale Pre-Replace Title")
        let t0 = Date(timeIntervalSince1970: 1_750_007_000)

        func submitAndFetch(_ path: String, line: UInt = #line) throws -> MCPReviewRequest {
            _ = try queue.submitVerified(
                library: library,
                path: path,
                expectedRevision: revA,
                requestedAt: t0,
                metadata: oldMeta,
                isAutomatic: false
            ) { library }
            return try XCTUnwrap(
                queue.pendingRequests(forLibraryID: library.id).first { $0.path == path },
                line: line
            )
        }

        // 1. Pre-drain delete + recreate with identical bytes A.
        let deleteURL = try writeUTF8(textA, to: "docs/deleted.md", in: libRoot)
        let staleDeletedReq = try submitAndFetch("docs/deleted.md")
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(staleDeletedReq, in: library), .matchesCurrentDisk)

        try FileManager.default.removeItem(at: deleteURL)
        _ = try writeUTF8(textA, to: "docs/deleted.md", in: libRoot)
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(staleDeletedReq, in: library),
            .stale(currentDiskRevision: revA),
            "Pre-delete pending generation must validate as stale even when recreated file has identical bytes."
        )
        try queue.complete(staleDeletedReq, resolution: .stale, completedAt: t0.addingTimeInterval(1))
        XCTAssertFalse(queue.hasAcknowledged(libraryID: library.id, path: "docs/deleted.md", revision: revA))

        let freshRecreated = try queue.submitVerified(
            library: library,
            path: "docs/deleted.md",
            expectedRevision: revA,
            requestedAt: t0.addingTimeInterval(2),
            metadata: nil,
            isAutomatic: false
        ) { library }
        XCTAssertTrue(freshRecreated.created)
        let freshReq = try XCTUnwrap(
            try queue.pendingRequests(forLibraryID: library.id).first { $0.path == "docs/deleted.md" }
        )
        XCTAssertEqual(MCPReviewQueue.validateOnDisk(freshReq, in: library), .matchesCurrentDisk)

        // 2. Pre-drain atomic A -> B -> A revert.
        _ = try writeUTF8(textA, to: "docs/atomic-revert.md", in: libRoot)
        let staleAtomicReq = try submitAndFetch("docs/atomic-revert.md")
        _ = try writeUTF8(textB, to: "docs/atomic-revert.md", in: libRoot)
        _ = try writeUTF8(textA, to: "docs/atomic-revert.md", in: libRoot)
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(staleAtomicReq, in: library),
            .stale(currentDiskRevision: revA)
        )

        // 3. Pre-drain in-place A -> B -> A overwrite (same inode, incremented ATTR_CMN_GEN_COUNT).
        let inPlaceURL = try writeUTF8(textA, to: "docs/inplace-revert.md", in: libRoot)
        let staleInPlaceReq = try submitAndFetch("docs/inplace-revert.md")
        try overwriteInPlace(textB, at: inPlaceURL)
        try overwriteInPlace(textA, at: inPlaceURL)
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(staleInPlaceReq, in: library),
            .stale(currentDiskRevision: revA)
        )

        // 4. Pre-drain path reuse via moving another file with identical bytes into the same path.
        let reuseURL = try writeUTF8(textA, to: "docs/reuse.md", in: libRoot)
        let staleReuseReq = try submitAndFetch("docs/reuse.md")
        let stagedCopyURL = try writeUTF8(textA, to: "docs/staged.md", in: libRoot)
        try FileManager.default.removeItem(at: reuseURL)
        try FileManager.default.moveItem(at: stagedCopyURL, to: reuseURL)
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(staleReuseReq, in: library),
            .stale(currentDiskRevision: revA)
        )
    }
}
