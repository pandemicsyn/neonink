import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class RevisionReviewStorageSafetyTests: XCTestCase {
    // MARK: - Helpers

    private func posixPermissions(at url: URL) throws -> mode_t {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st.st_mode & 0o777
    }

    private func assertStorageFailure(
        _ error: Error,
        _ context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case RevisionReviewStoreError.storageIOFailure = error else {
            return XCTFail("Expected storageIOFailure \(context), got \(error)", file: file, line: line)
        }
    }

    // MARK: - 1. Symlink at RevisionReview Directory Level

    func testSymlinkAtRevisionReviewDirectoryBlocksReadsWritesAndCleanup() throws {
        let appDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewApp")
        let sentinelDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewSentinel")

        let sentinelSnapshots = sentinelDir.appendingPathComponent("snapshots", isDirectory: true)
        let sentinelNested = sentinelSnapshots.appendingPathComponent("nested-user-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: sentinelNested, withIntermediateDirectories: true)

        let sentinelUUIDFile = "\(UUID().uuidString).utf8"
        let sentinelSnapshotText = "# User Sentinel Snapshot\n"
        try Data(sentinelSnapshotText.utf8).write(
            to: sentinelSnapshots.appendingPathComponent(sentinelUUIDFile),
            options: .atomic
        )
        try Data("keep user note".utf8).write(
            to: sentinelSnapshots.appendingPathComponent("user-note.md"),
            options: .atomic
        )
        try Data("nested user file".utf8).write(
            to: sentinelNested.appendingPathComponent("keep.txt"),
            options: .atomic
        )
        try Data("{\"schemaVersion\":1,\"libraries\":{}}".utf8).write(
            to: sentinelDir.appendingPathComponent("state.json"),
            options: .atomic
        )
        try Data("important".utf8).write(
            to: sentinelDir.appendingPathComponent("important.md"),
            options: .atomic
        )

        // An empty folder exposes path-based changes that leave every file's bytes alone.
        try FileManager.default.createDirectory(
            at: sentinelDir.appendingPathComponent("empty-folder", isDirectory: true),
            withIntermediateDirectories: false
        )
        let sentinelBefore = try snapshotDirectoryInventory(at: sentinelDir)

        let stateURL = appDir.appendingPathComponent("state.json", isDirectory: false)
        let reviewLinkURL = appDir.appendingPathComponent("RevisionReview", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: reviewLinkURL, withDestinationURL: sentinelDir)

        let engine = RevisionReviewStorageEngine(stateURL: stateURL)

        XCTAssertThrowsError(try RevisionReviewStore(stateURL: stateURL)) { error in
            guard case RevisionReviewStoreError.storageIOFailure = error else {
                return XCTFail("Expected storageIOFailure for symlinked RevisionReview, got \(error)")
            }
        }

        XCTAssertThrowsError(try engine.saveState(PersistedRevisionReviewStore())) { error in
            assertStorageFailure(error, "on saveState through symlink")
        }

        XCTAssertThrowsError(try engine.writeSnapshotText("# Redirected Write")) { error in
            assertStorageFailure(error, "on writeSnapshotText through symlink")
        }

        let readResult = engine.readVerifiedSnapshotText(
            fileName: sentinelUUIDFile,
            expectedSHA256: sha256(sentinelSnapshotText)
        )
        XCTAssertEqual(readResult, .failure(.corrupted))

        engine.deleteSnapshotFiles([sentinelUUIDFile, "user-note.md", "nested-user-dir"])

        let sentinelAfter = try snapshotDirectoryInventory(at: sentinelDir)
        XCTAssertEqual(sentinelBefore, sentinelAfter, "Sentinel directory must remain completely untouched")
    }

    // MARK: - 2. Symlink at Snapshots Directory Level

    func testSymlinkAtSnapshotsDirectoryBlocksReadsWritesAndCleanup() async throws {
        let appDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewApp")
        let sentinelDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewSnapshotsSentinel")

        let stateURL = appDir.appendingPathComponent("state.json", isDirectory: false)
        let store = try RevisionReviewStore(stateURL: stateURL)
        let engine = RevisionReviewStorageEngine(stateURL: stateURL)

        let docID = DocumentID(libraryID: UUID(), relativePath: "plan.md")
        let v1 = "# Plan v1\n"
        let v2 = "# Plan v2\n"
        let auth1 = DocumentRevisionAuthority(revision: sha256(v1), revisionGeneration: 0)
        let auth2 = DocumentRevisionAuthority(revision: sha256(v2), revisionGeneration: 1)

        _ = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: auth1,
            current: auth1,
            sourceText: v1,
            trigger: .reviewStarted
        )

        let realSnapshotFile = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path).first
        )

        // Populate external sentinel folder with a matching-name UUID file, another UUID file,
        // an unrelated file, and a nested user subdirectory.
        let sentinelNested = sentinelDir.appendingPathComponent("user-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: sentinelNested, withIntermediateDirectories: true)

        let sentinelOtherUUID = "\(UUID().uuidString).utf8"
        try Data(v1.utf8).write(
            to: sentinelDir.appendingPathComponent(realSnapshotFile),
            options: .atomic
        )
        try Data("other sentinel".utf8).write(
            to: sentinelDir.appendingPathComponent(sentinelOtherUUID),
            options: .atomic
        )
        try Data("keep".utf8).write(
            to: sentinelDir.appendingPathComponent("notes.md"),
            options: .atomic
        )
        try Data("nested".utf8).write(
            to: sentinelNested.appendingPathComponent("secret.txt"),
            options: .atomic
        )

        // An empty folder exposes path-based changes that leave every file's bytes alone.
        try FileManager.default.createDirectory(
            at: sentinelDir.appendingPathComponent("empty-folder", isDirectory: true),
            withIntermediateDirectories: false
        )
        let sentinelBefore = try snapshotDirectoryInventory(at: sentinelDir)

        // Replace snapshots/ with a symlink to sentinelDir while store is open.
        try FileManager.default.removeItem(at: store.snapshotsDirectoryURL)
        try FileManager.default.createSymbolicLink(
            at: store.snapshotsDirectoryURL,
            withDestinationURL: sentinelDir
        )

        // Runtime reads must refuse to follow snapshots symlink.
        let snapshotAfterSwap = await store.baselineSnapshot(for: docID)
        XCTAssertNil(snapshotAfterSwap)

        let comparison = await store.compareAgainstBaseline(
            documentID: docID,
            current: auth1,
            currentSourceText: v1
        )
        XCTAssertFalse(comparison.canDisplayDiff)
        XCTAssertEqual(comparison.unavailableReason, .corruptedSnapshot)

        XCTAssertEqual(
            engine.readVerifiedSnapshotText(fileName: realSnapshotFile, expectedSHA256: sha256(v1)),
            .failure(.corrupted)
        )

        // Runtime writes must refuse to follow snapshots symlink.
        do {
            _ = try await store.advanceBaseline(
                documentID: docID,
                expected: auth2,
                current: auth2,
                sourceText: v2
            )
            XCTFail("Expected advanceBaseline to fail closed when snapshots is a symlink")
        } catch let error as RevisionReviewStoreError {
            guard case .storageIOFailure = error else {
                return XCTFail("Expected storageIOFailure, got \(error)")
            }
        }

        XCTAssertThrowsError(try engine.writeSnapshotText(v2)) { error in
            assertStorageFailure(error, "on writeSnapshotText")
        }

        // Cleanup operations (clearBaseline, deleteSnapshotFiles) must not touch sentinelDir.
        try await store.clearBaseline(for: docID)
        engine.deleteSnapshotFiles([realSnapshotFile, sentinelOtherUUID, "notes.md", "user-folder"])

        // Re-opening, which prunes orphans, must fail closed and leave sentinelDir intact.
        XCTAssertThrowsError(try RevisionReviewStore(stateURL: stateURL)) { error in
            assertStorageFailure(error, "when reopening symlinked snapshots")
        }

        let sentinelAfter = try snapshotDirectoryInventory(at: sentinelDir)
        XCTAssertEqual(sentinelBefore, sentinelAfter, "Sentinel directory must remain completely untouched")
    }

    // MARK: - 3. Nonrecursive Canonical UUID.utf8 Regular-File-Only Cleanup

    func testCleanupPrunesOnlyGenuineCanonicalOrphanAndPreservesUnrelatedEntries() async throws {
        let appDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewOrphanSafety")
        let externalDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewExternalTarget")

        let stateURL = appDir.appendingPathComponent("state.json", isDirectory: false)
        let store = try RevisionReviewStore(stateURL: stateURL)
        let engine = RevisionReviewStorageEngine(stateURL: stateURL)

        let docID = DocumentID(libraryID: UUID(), relativePath: "spec.md")
        let healthyText = "# Healthy Baseline\n"
        let auth = DocumentRevisionAuthority(revision: sha256(healthyText), revisionGeneration: 0)

        _ = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: auth,
            current: auth,
            sourceText: healthyText,
            trigger: .reviewStarted
        )

        let snapshotsDir = store.snapshotsDirectoryURL
        let healthyFile = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: snapshotsDir.path).first
        )

        // 1. Genuine canonical UUID.utf8 regular orphan file (must be pruned).
        let genuineOrphanName = "\(UUID().uuidString).utf8"
        let genuineOrphanURL = snapshotsDir.appendingPathComponent(genuineOrphanName)
        try Data("genuine orphan".utf8).write(to: genuineOrphanURL, options: .atomic)

        // 2. Unrelated regular files (must NEVER be removed).
        let unrelatedNoteURL = snapshotsDir.appendingPathComponent("notes.md")
        let unrelatedUTF8URL = snapshotsDir.appendingPathComponent("custom.utf8")
        let lowercaseUUIDName = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee.utf8"
        let lowercaseUUIDURL = snapshotsDir.appendingPathComponent(lowercaseUUIDName)
        let hiddenFileURL = snapshotsDir.appendingPathComponent(".keep.utf8")
        try Data("note".utf8).write(to: unrelatedNoteURL, options: .atomic)
        try Data("custom".utf8).write(to: unrelatedUTF8URL, options: .atomic)
        try Data("lowercase".utf8).write(to: lowercaseUUIDURL, options: .atomic)
        try Data("hidden".utf8).write(to: hiddenFileURL, options: .atomic)

        // 3. Unrelated directory and directory masquerading with canonical UUID.utf8 name (must NEVER be removed).
        let unrelatedDirURL = snapshotsDir.appendingPathComponent("unrelated-folder", isDirectory: true)
        let unrelatedNestedFile = unrelatedDirURL.appendingPathComponent("child.txt")
        try FileManager.default.createDirectory(at: unrelatedDirURL, withIntermediateDirectories: true)
        try Data("do not delete dir".utf8).write(to: unrelatedNestedFile, options: .atomic)

        let uuidDirName = "\(UUID().uuidString).utf8"
        let uuidDirURL = snapshotsDir.appendingPathComponent(uuidDirName, isDirectory: true)
        let uuidDirChildURL = uuidDirURL.appendingPathComponent("inner.txt")
        try FileManager.default.createDirectory(at: uuidDirURL, withIntermediateDirectories: true)
        try Data("do not delete uuid dir".utf8).write(to: uuidDirChildURL, options: .atomic)

        // 4. Symlink masquerading with canonical UUID.utf8 name (must NEVER be unlinked or followed).
        let externalTargetURL = externalDir.appendingPathComponent("target.txt")
        try Data("external target".utf8).write(to: externalTargetURL, options: .atomic)
        let uuidSymlinkName = "\(UUID().uuidString).utf8"
        let uuidSymlinkURL = snapshotsDir.appendingPathComponent(uuidSymlinkName)
        try FileManager.default.createSymbolicLink(at: uuidSymlinkURL, withDestinationURL: externalTargetURL)

        let reopened = try RevisionReviewStore(stateURL: stateURL)

        engine.deleteSnapshotFiles([
            "notes.md",
            "custom.utf8",
            lowercaseUUIDName,
            ".keep.utf8",
            "unrelated-folder",
            uuidDirName,
            uuidSymlinkName
        ])

        // Genuine orphan is pruned; healthy snapshot remains intact.
        XCTAssertFalse(FileManager.default.fileExists(atPath: genuineOrphanURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotsDir.appendingPathComponent(healthyFile).path))
        let reopenedSnap = await reopened.baselineSnapshot(for: docID)
        XCTAssertEqual(reopenedSnap?.text, healthyText)

        // Every unrelated file, directory, UUID-named directory, and UUID-named symlink stays intact.
        XCTAssertEqual(try Data(contentsOf: unrelatedNoteURL), Data("note".utf8))
        XCTAssertEqual(try Data(contentsOf: unrelatedUTF8URL), Data("custom".utf8))
        XCTAssertEqual(try Data(contentsOf: lowercaseUUIDURL), Data("lowercase".utf8))
        XCTAssertEqual(try Data(contentsOf: hiddenFileURL), Data("hidden".utf8))
        XCTAssertEqual(try Data(contentsOf: unrelatedNestedFile), Data("do not delete dir".utf8))
        XCTAssertEqual(try Data(contentsOf: uuidDirChildURL), Data("do not delete uuid dir".utf8))

        var linkStat = stat()
        XCTAssertEqual(Darwin.lstat(uuidSymlinkURL.path, &linkStat), 0)
        XCTAssertEqual(linkStat.st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: externalTargetURL), Data("external target".utf8))
    }

    // MARK: - 4. Owner-Only Permissions, Atomic Commits & State Symlink Refusal

    func testNewArtifactsHaveOwnerOnlyPermissionsAndRefuseStateSymlink() async throws {
        let appDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewPermissions")
        let sentinelDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewStateSentinel")

        let stateURL = appDir.appendingPathComponent("state.json", isDirectory: false)
        let store = try RevisionReviewStore(stateURL: stateURL)
        let engine = RevisionReviewStorageEngine(stateURL: stateURL)

        let docID = DocumentID(libraryID: UUID(), relativePath: "doc.md")
        let text = "# Permissions Check\n"
        let auth = DocumentRevisionAuthority(revision: sha256(text), revisionGeneration: 0)

        _ = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: auth,
            current: auth,
            sourceText: text,
            trigger: .reviewStarted
        )
        let approval = try await store.approveByHuman(documentID: docID, expected: auth, current: auth)
        guard case .approved = approval else {
            return XCTFail("Expected .approved, got \(approval)")
        }

        XCTAssertEqual(try posixPermissions(at: store.storageDirectoryURL), 0o700)
        XCTAssertEqual(try posixPermissions(at: store.snapshotsDirectoryURL), 0o700)
        XCTAssertEqual(try posixPermissions(at: store.storeFileURL), 0o600)

        let snapshotEntries = try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)
        XCTAssertEqual(snapshotEntries.count, 1)
        let snapshotName = try XCTUnwrap(snapshotEntries.first)
        XCTAssertTrue(ReviewSnapshotFiles.isSnapshot(snapshotName))
        let snapshotID = try XCTUnwrap(UUID(uuidString: (snapshotName as NSString).deletingPathExtension))
        XCTAssertEqual(snapshotName, "\(snapshotID.uuidString).utf8")
        XCTAssertEqual(
            try posixPermissions(at: store.snapshotsDirectoryURL.appendingPathComponent(snapshotName)),
            0o600
        )

        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: store.storageDirectoryURL.path)
        XCTAssertFalse(rootEntries.contains { $0.hasSuffix(".tmp") })
        XCTAssertFalse(snapshotEntries.contains { $0.hasSuffix(".tmp") })

        // Opening a store sweeps staging files, so confirm the replacement commit only after checking for them.
        let reopened = try RevisionReviewStore(stateURL: stateURL)
        let approvedAfterReopen = await reopened.isRevisionApproved(documentID: docID, current: auth)
        XCTAssertTrue(approvedAfterReopen)

        // Replacing state.json with a symlink must fail closed on both load and save.
        let externalStateURL = sentinelDir.appendingPathComponent("external-state.json")
        let externalBytes = Data("{\"schemaVersion\":1,\"libraries\":{}}".utf8)
        try externalBytes.write(to: externalStateURL, options: .atomic)
        try FileManager.default.removeItem(at: store.storeFileURL)
        try FileManager.default.createSymbolicLink(at: store.storeFileURL, withDestinationURL: externalStateURL)
        let linkDestination = try FileManager.default.destinationOfSymbolicLink(atPath: store.storeFileURL.path)

        XCTAssertThrowsError(try RevisionReviewStore(stateURL: stateURL)) { error in
            guard case RevisionReviewStoreError.corruptedStateFile = error else {
                return XCTFail("Expected corruptedStateFile for symlinked state.json, got \(error)")
            }
        }
        // Reading the destination throws when the entry is no longer a symlink.
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: store.storeFileURL.path),
            linkDestination
        )

        XCTAssertThrowsError(try engine.saveState(PersistedRevisionReviewStore())) { error in
            assertStorageFailure(error, "when overwriting symlinked state.json")
        }
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: store.storeFileURL.path),
            linkDestination
        )

        XCTAssertEqual(try Data(contentsOf: externalStateURL), externalBytes)
    }

    // MARK: - 5. Bounded Regular File Reads & Canonical Name Validation

    func testBoundedSnapshotReadsRejectOversizedFilesAndNonCanonicalNames() throws {
        let appDir = try makeTempDirectory(prefix: "RevisionReviewBounds")
        defer { try? FileManager.default.removeItem(at: appDir) }

        let stateURL = appDir.appendingPathComponent("state.json", isDirectory: false)
        let engine = RevisionReviewStorageEngine(stateURL: stateURL)

        let payload = String(repeating: "a", count: 32)
        let written = try engine.writeSnapshotText(payload)

        XCTAssertEqual(
            engine.readVerifiedSnapshotText(
                fileName: written.fileName,
                expectedSHA256: written.contentSHA256,
                maxBytes: 16
            ),
            .failure(.corrupted)
        )
        XCTAssertEqual(
            engine.readVerifiedSnapshotText(
                fileName: written.fileName,
                expectedSHA256: written.contentSHA256,
                maxBytes: 32
            ),
            .success(payload)
        )
        XCTAssertEqual(
            engine.readVerifiedSnapshotText(
                fileName: "../escape.utf8",
                expectedSHA256: written.contentSHA256
            ),
            .failure(.corrupted)
        )
        XCTAssertEqual(
            engine.readVerifiedSnapshotText(
                fileName: "orphan.utf8",
                expectedSHA256: written.contentSHA256
            ),
            .failure(.corrupted)
        )
    }
}

extension RevisionReviewStorageSafetyTests {
    func testFirstInterruptedSnapshotIsPrunedOnlyByReconciliation() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let engine = RevisionReviewStorageEngine(stateURL: url)
        let staged = try engine.writeSnapshotText("private baseline")
        let unrelated = engine.snapshotsDirectoryURL.appendingPathComponent("keep.utf8")
        try Data("keep".utf8).write(to: unrelated)
        XCTAssertFalse(try engine.hasRecords(forLibraryID: UUID()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: engine.storeFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: engine.snapshotsDirectoryURL.appendingPathComponent(staged.fileName).path))
        _ = try RevisionReviewStore(stateURL: url)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: engine.snapshotsDirectoryURL.path), ["keep.utf8"])
    }

    func testSnapshotStorageCeilingSurvivesCustomPolicyAndReopen() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let limit = RevisionReviewStorageEngine.maxSnapshotFileBytes
        let policy = RevisionReviewRetentionPolicy(maxBytesPerDocument: limit * 2, maxTotalBytes: limit * 2)
        let store = try RevisionReviewStore(stateURL: url, retentionPolicy: policy)
        let id = DocumentID(libraryID: UUID(), relativePath: "boundary.md")
        let oversized = DocumentID(libraryID: id.libraryID, relativePath: "oversized.md")
        let text = String(repeating: "a", count: limit)
        let expected = RevisionBaselineSnapshotUnavailableReason.exceedsPerDocumentLimit(actualBytes: limit + 1, limitBytes: limit)
        for (doc, source) in [(id, text), (oversized, text + "b")] {
            let auth = DocumentRevisionAuthority(revision: sha256(source), revisionGeneration: 1)
            let capture = try await store.captureBaselineIfNeeded(documentID: doc, expected: auth, current: auth, sourceText: source, trigger: .reviewStarted)
            guard case .captured(let metadata) = capture else { return XCTFail("Expected baseline metadata") }
            XCTAssertEqual(metadata.snapshotUnavailableReason, doc == id ? nil : expected)
        }
        let reopened = try RevisionReviewStore(stateURL: url, retentionPolicy: policy)
        let retained = await reopened.baselineSnapshot(for: id)
        let skipped = await reopened.baseline(for: oversized)
        XCTAssertEqual(retained?.text.utf8.count, limit)
        XCTAssertEqual(skipped?.snapshotUnavailableReason, expected)
    }

    func testReviewErrorsKeepPathsAndDiagnosticsOutOfWarnings() {
        let path = "/Users/example/private/store.json"
        let detail = "secret-decode-detail"
        for error in [RevisionReviewStoreError.corruptedStateFile(path: path, underlyingDescription: detail),
                      .storageIOFailure(operation: detail, path: path, underlyingDescription: detail)] {
            XCTAssertFalse(error.localizedDescription.contains(path))
            XCTAssertFalse(error.localizedDescription.contains(detail))
            XCTAssertTrue(error.localizedDescription.contains("try again"))
        }
    }

    func testDiskProbeSkipsCleanupAndRejectsInvalidState() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        let store = try await RevisionReviewStore.open(stateURL: stateURL)
        let id = DocumentID(libraryID: UUID(), relativePath: "plan.md")
        XCTAssertFalse(try store.hasRecords(forLibraryID: id.libraryID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storageDirectoryURL.path))
        let authority = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        _ = try await store.captureBaselineIfNeeded(
            documentID: id, expected: authority, current: authority, sourceText: "A", trigger: .reviewStarted
        )
        let stateTemp = store.storageDirectoryURL.appendingPathComponent(".state.json.\(UUID().uuidString).tmp")
        let snapshotTemp = store.snapshotsDirectoryURL.appendingPathComponent(".\(UUID().uuidString).utf8.\(UUID().uuidString).tmp")
        let orphan = store.snapshotsDirectoryURL.appendingPathComponent("\(UUID().uuidString).utf8")
        let unrelated = store.storageDirectoryURL.appendingPathComponent(".state.json.other.tmp")
        let files = [stateTemp, snapshotTemp, orphan]
        for file in files + [unrelated] { try Data().write(to: file) }
        XCTAssertTrue(try store.hasRecords(forLibraryID: id.libraryID))
        XCTAssertFalse(try store.hasRecords(forLibraryID: UUID()))
        for file in files { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        _ = try RevisionReviewStore(stateURL: stateURL)
        for file in files { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))

        let encoded = try String(contentsOf: store.storeFileURL, encoding: .utf8)
        XCTAssertFalse(encoded.contains("\n"))
        let mismatched = encoded.replacingOccurrences(of: #""relativePath":"plan.md""#, with: #""relativePath":"other.md""#)
        XCTAssertTrue(mismatched.contains(#""plan.md":{"#))
        XCTAssertTrue(mismatched.contains(#""relativePath":"other.md""#))
        try Data(mismatched.utf8).write(to: store.storeFileURL)
        XCTAssertThrowsError(try store.hasRecords(forLibraryID: id.libraryID)) { error in
            guard case RevisionReviewStoreError.corruptedStateFile = error else {
                return XCTFail("Expected corruptedStateFile for a mismatched document path, got \(error)")
            }
        }
        try Data(#"{"schemaVersion":2,"libraries":{}}"#.utf8).write(to: store.storeFileURL)
        XCTAssertThrowsError(try store.hasRecords(forLibraryID: id.libraryID)) {
            XCTAssertEqual($0 as? RevisionReviewStoreError, .unsupportedSchemaVersion(found: 2, supported: 1))
        }
    }

    func testSameSizeCorruptionIsVerifiedOnUseAndCanRecoverWithoutReload() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: stateURL)
        let id = DocumentID(libraryID: UUID(), relativePath: "plan.md")
        let authority = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        _ = try await store.captureBaselineIfNeeded(
            documentID: id, expected: authority, current: authority, sourceText: "A", trigger: .reviewStarted
        )
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store.snapshotsDirectoryURL, includingPropertiesForKeys: nil).first)
        try Data("B".utf8).write(to: file)
        let reopened = try await RevisionReviewStore.open(stateURL: stateURL)
        let metadata = await reopened.baseline(for: id)
        XCTAssertEqual(metadata?.snapshotUnavailableReason, .corruptedSnapshot)
        let invalid = await reopened.baselineSnapshot(for: id)
        XCTAssertNil(invalid)
        let comparison = await reopened.compareAgainstBaseline(documentID: id, current: authority, currentSourceText: "A")
        XCTAssertEqual(comparison.unavailableReason, .corruptedSnapshot)
        XCTAssertNil(comparison.baselineText)
        try Data("A".utf8).write(to: file)
        let restored = await reopened.baselineSnapshot(for: id)
        XCTAssertEqual(restored?.text, "A")
        try Data("B".utf8).write(to: file)
        let changed = await reopened.baseline(for: id)
        XCTAssertEqual(changed?.snapshotUnavailableReason, .corruptedSnapshot)
    }

    func testV1WireCompatibilityAndUnknownBaselineValuesPreserveApproval() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: stateURL, retentionPolicy: .init(maxBytesPerDocument: 1))
        let libraryID = UUID()
        let documents: [(id: DocumentID, format: DocumentFormat)] = [
            (DocumentID(libraryID: libraryID, relativePath: "report.html"), .html),
            (DocumentID(libraryID: libraryID, relativePath: "plan.md"), .markdown)
        ]
        let authority = DocumentRevisionAuthority(revision: sha256("AB"), revisionGeneration: 1)
        for (id, _) in documents {
            _ = try await store.captureBaselineIfNeeded(
                documentID: id, expected: authority, current: authority, sourceText: "AB", trigger: .commentCreated
            )
            _ = try await store.approveByHuman(documentID: id, expected: authority, current: authority)
        }
        let encoded = try String(contentsOf: store.storeFileURL, encoding: .utf8)
        let reason = #"{"exceedsPerDocumentLimit":{"actualBytes":2,"limitBytes":1}}"#
        XCTAssertTrue(encoded.contains(reason))
        let original = try RevisionReviewStore(stateURL: stateURL)
        for (id, _) in documents {
            let baseline = await original.baseline(for: id)
            XCTAssertEqual(baseline?.snapshotUnavailableReason, .exceedsPerDocumentLimit(actualBytes: 2, limitBytes: 1))
        }
        let future = encoded.replacingOccurrences(of: reason, with: #"{"futureReason":{}}"#)
            .replacingOccurrences(of: #""format":"html""#, with: #""format":"futureFormat""#)
            .replacingOccurrences(of: #""format":"markdown""#, with: #""format":"futureFormat""#)
            .replacingOccurrences(of: #""commentCreated""#, with: #""futureTrigger""#)
        // Each document stores its format on the record and on the baseline.
        XCTAssertEqual(future.components(separatedBy: #""format":"futureFormat""#).count - 1, documents.count * 2)
        try Data(future.utf8).write(to: store.storeFileURL)
        let reopened = try RevisionReviewStore(stateURL: stateURL)
        for (id, format) in documents {
            let baseline = await reopened.baseline(for: id)
            XCTAssertEqual(baseline?.snapshotUnavailableReason, .notCaptured)
            XCTAssertEqual(baseline?.format, format)
            XCTAssertEqual(baseline?.trigger, .reviewStarted)
            let approved = await reopened.isRevisionApproved(documentID: id, current: authority)
            XCTAssertTrue(approved, id.relativePath)
        }
    }

    func testTombstoneCountAndAgePreserveActiveApprovalAndRecentDeletion() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let stateURL = root.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: stateURL, tombstonePolicy: .init(maxTombstoneCount: 2, maxTombstoneAge: 10))
        let id = DocumentID(libraryID: UUID(), relativePath: "active.md")
        let authority = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        let start = Date(timeIntervalSinceReferenceDate: 100)
        _ = try await store.approveByHuman(documentID: id, expected: authority, current: authority, at: start)
        let deleted = (0...2).map { DocumentID(libraryID: id.libraryID, relativePath: "\($0).md") }
        for (index, doc) in deleted.enumerated() {
            let date = start.addingTimeInterval(Double(index))
            _ = try await store.observeRevision(documentID: doc, current: authority, at: date)
            try await store.handleDocumentDeleted(doc, at: date)
        }
        let oldest = await store.hasTrackedRecord(for: deleted[0])
        let middle = await store.hasTrackedRecord(for: deleted[1])
        XCTAssertFalse(oldest)
        XCTAssertTrue(middle)
        let other = DocumentID(libraryID: UUID(), relativePath: "other.md")
        _ = try await store.observeRevision(documentID: other, current: authority, at: start.addingTimeInterval(12))
        let reopened = try RevisionReviewStore(stateURL: stateURL)
        let expired = await reopened.hasTrackedRecord(for: deleted[1])
        let recent = await reopened.hasTrackedRecord(for: deleted[2])
        let approved = await reopened.isRevisionApproved(documentID: id, current: authority)
        XCTAssertFalse(expired)
        XCTAssertTrue(recent)
        XCTAssertTrue(approved)
    }
}
