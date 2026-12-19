import Foundation
@testable import NeonInkCore
import XCTest

final class MCPReviewQueueTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkMCPReviewTests") throws -> URL {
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

    private func sha256(_ text: String) -> String {
        DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))
    }

    // MARK: - Storage Isolation & Wire Format

    func testQueueStorageDerivedFromStateURLOutsideLibrariesAndDisposableIndex() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueIsolation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("PrivateLibrary", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let html = "<!doctype html><html><body><h1>Bench</h1></body></html>"
        _ = try writeUTF8(html, to: "reports/bench.html", in: libRoot)
        let beforeLib = try directorySnapshot(at: libRoot)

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

        // Verify library directory stayed completely read-only.
        XCTAssertEqual(try directorySnapshot(at: libRoot), beforeLib)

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
        XCTAssertEqual(pending[0].libraryID, library.id)
        XCTAssertEqual(pending[0].path, "reports/bench.html")
        XCTAssertEqual(pending[0].revision, rev)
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
                XCTAssertFalse(description.contains(libRoot.path), "Error leaked root path: \(description)")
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

        // Valid Markdown and HTML extensions succeed.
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

        // Complete as applied -> durable dedup persists across fresh queue instances.
        try queueB.complete(pending[0], resolution: .applied)
        XCTAssertTrue(try queueB.pendingRequests().isEmpty)
        XCTAssertTrue(queueB.hasAcknowledged(libraryID: library.id, path: "plan.md", revision: rev1))

        let queueAfterRestart = MCPReviewQueue(stateURL: stateURL)
        XCTAssertFalse(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev1))

        // New revision for same path is accepted as new.
        XCTAssertTrue(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev2))
        let pending2 = try queueAfterRestart.pendingRequests()
        XCTAssertEqual(pending2.count, 1)
        XCTAssertEqual(pending2[0].revision, rev2)

        // Complete as alreadyReviewed -> also durably deduplicated.
        try queueAfterRestart.complete(pending2[0], resolution: .alreadyReviewed)
        XCTAssertFalse(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev2))

        // Stale resolution removes pending without poisoning acknowledged ledger.
        let rev3 = sha256("# Plan v3\n")
        XCTAssertTrue(try queueAfterRestart.submit(library: library, path: "plan.md", revision: rev3))
        let pending3 = try queueAfterRestart.pendingRequests()
        XCTAssertEqual(pending3.count, 1)
        try queueAfterRestart.complete(pending3[0], resolution: .stale)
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
        XCTAssertEqual(pending[0].revision, rev)
    }

    // MARK: - On-Disk Validation & Symlink Escape Defense

    func testValidateOnDiskRejectsSymlinkEscapesExcludedAndStaleRevisions() throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueDiskValidation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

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
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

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
        let pinnedRootBefore = try MCPFileAccess.openPinnedRoot(for: library)
        let caseSensitive = pinnedRootBefore.isCaseSensitiveVolume
        pinnedRootBefore.close()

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
        let pinnedRootAfter = try MCPFileAccess.openPinnedRoot(for: library)
        defer { pinnedRootAfter.close() }
        if !caseSensitive {
            let hashed = try MCPFileAccess.hashFileWithCanonicalPathUnderPinnedRoot(
                pinnedRoot: pinnedRootAfter,
                library: library,
                path: "plans/migration.md"
            )
            XCTAssertEqual(hashed.revision, planRev)
            XCTAssertEqual(hashed.canonicalPath, "Plans/Migration.md")

            let hashedDir = try MCPFileAccess.hashFileWithCanonicalPathUnderPinnedRoot(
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
        try FileManager.default.createDirectory(at: subLibDir, withIntermediateDirectories: true)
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
            try FileManager.default.createDirectory(at: realLibDir, withIntermediateDirectories: true)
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
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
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

        await fulfillment(of: [wakeA, wakeB], timeout: 3.0)
        await taskA.value
        taskB.cancel()
        await taskB.value
        XCTAssertEqual(sharedQueue.wakeSubscriberCountForTesting, 0)

        let pending = try sharedQueue.pendingRequests()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending[0].path, "unchanged.md")

        // Separate queue instances still share durable storage on disk (crash/restart recovery).
        let reloadedQueue = MCPReviewQueue(stateURL: stateURL)
        let reloadedPending = try reloadedQueue.pendingRequests()
        XCTAssertEqual(reloadedPending.count, 1)
        XCTAssertEqual(reloadedPending[0].id, pending[0].id)
    }

    func testWakeStreamBuffersWakeArrivingDuringActiveDrain() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPQueueWakeBuffer")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json")
        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)

        let queue = MCPReviewQueue(stateURL: stateURL)
        let enteredFirstDrain = expectation(description: "Consumer entered first drain")
        let sawFollowUpWake = expectation(description: "Consumer received buffered follow-up wake")
        let gate = AsyncStream<Void>.makeStream()

        let consumer: Task<Void, Never>
        do {
            let stream = queue.wakeStream()
            consumer = Task {
                var wakes = 0
                for await _ in stream {
                    wakes += 1
                    if wakes == 1 {
                        enteredFirstDrain.fulfill()
                        for await _ in gate.stream {
                            break
                        }
                    } else if wakes == 2 {
                        sawFollowUpWake.fulfill()
                        break
                    }
                }
            }
        }
        defer { consumer.cancel() }

        XCTAssertTrue(try queue.submit(library: library, path: "first.md", revision: sha256("# First\n")))
        await fulfillment(of: [enteredFirstDrain], timeout: 3.0)

        // Burst submissions during an active drain coalesce into one buffered follow-up wake.
        XCTAssertTrue(try queue.submit(library: library, path: "second.md", revision: sha256("# Second\n")))
        XCTAssertTrue(try queue.submit(library: library, path: "third.md", revision: sha256("# Third\n")))
        gate.continuation.yield(())
        gate.continuation.finish()

        await fulfillment(of: [sawFollowUpWake], timeout: 3.0)
        await consumer.value
        XCTAssertEqual(queue.wakeSubscriberCountForTesting, 0)
        XCTAssertEqual(try queue.pendingRequests(forLibraryID: library.id).count, 3)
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
            XCTAssertEqual(count, 0)
            finished.fulfill()
        }
        defer { consumer.cancel() }

        await fulfillment(of: [finished], timeout: 2.0)
        await consumer.value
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
        try queue.complete(pendingA[0], resolution: .applied)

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
        XCTAssertEqual(unreadRow.changeKind.badgeLabel, "Requested")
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

        // 6. Re-review on change: HTML report reviewed at v1 -> changed to v2 -> returns to Needs Review!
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
        let htmlV2BeforeReq = await reloadedStore.documentState(for: htmlReportID)
        XCTAssertEqual(htmlV2BeforeReq?.status, .unread)
        XCTAssertEqual(htmlV2BeforeReq?.isCurrentRevisionReviewed, false)
        XCTAssertEqual(htmlV2BeforeReq?.isCurrentRevisionReviewRequested, false)

        let htmlV2Outcome = try await reloadedStore.applyReviewRequest(
            documentID: htmlReportID,
            expectedRevision: revHTML2,
            at: t3.addingTimeInterval(11)
        )
        guard case .requested(let htmlV2State) = htmlV2Outcome else {
            return XCTFail("Expected .requested for updated HTML report v2, got \(htmlV2Outcome)")
        }
        XCTAssertEqual(htmlV2State.status, .unread)
        XCTAssertEqual(htmlV2State.inboxReason, .changed)
        XCTAssertTrue(htmlV2State.isCurrentRevisionReviewRequested)
        XCTAssertFalse(htmlV2State.isCurrentRevisionReviewed)

        let updatedRows = ReviewInboxPresentationAdapter.makeRowItems(
            from: [htmlV2State],
            libraryNamesByID: [libID: "Project"]
        )
        XCTAssertEqual(updatedRows.first?.changeKind, .modified)
        XCTAssertEqual(updatedRows.first?.isReviewRequested, true)
        XCTAssertTrue(updatedRows.first?.changeSummary?.contains("review requested") == true)
    }
}
