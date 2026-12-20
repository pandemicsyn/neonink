import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class EditorDraftCleanupTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempWorkspace(prefix: String = "EditorDraftCleanupTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func canonicalHash(for seed: String) -> String {
        DocumentRevisionHasher.sha256Hex(data: Data(seed.utf8))
    }

    private func canonicalSlotFileName(libraryID: UUID, seed: String) -> String {
        "\(libraryID.uuidString.lowercased()).\(canonicalHash(for: seed)).draft.json"
    }

    private func pathExistsIgnoringSymlinkTarget(_ url: URL) -> Bool {
        var st = stat()
        return Darwin.lstat(url.path, &st) == 0
    }

    private actor CleanupTestGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var isReleased = false

        func wait() async {
            if isReleased { return }
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }

        func release() {
            isReleased = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }

    // MARK: - 1. Canonical Filename Shape Validation

    func testParseCanonicalDraftFileNameValidatesExactUUIDPrefixAndSHA256Shape() {
        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "notes/plan.md")
        let validName = EditorDraftStore.draftFileName(for: docID)
        XCTAssertEqual(EditorDraftStore.parseCanonicalDraftFileName(validName), libID)

        let lowerUUID = libID.uuidString.lowercased()
        let upperUUID = libID.uuidString.uppercased()
        let validHash = canonicalHash(for: "valid")
        let upperHash = validHash.uppercased()
        let shortHash = String(validHash.dropLast())
        let longHash = validHash + "a"
        let nonHexHash = "g" + String(validHash.dropFirst())

        let malformedNames = [
            "\(upperUUID).\(validHash).draft.json",
            "\(lowerUUID).\(upperHash).draft.json",
            "\(lowerUUID).\(shortHash).draft.json",
            "\(lowerUUID).\(longHash).draft.json",
            "\(lowerUUID).\(nonHexHash).draft.json",
            "\(lowerUUID).\(validHash).draft.json.bak",
            "\(lowerUUID).\(validHash).draft.json.tmp",
            "\(lowerUUID).\(validHash).extra.draft.json",
            ".\(lowerUUID).\(validHash).draft.json",
            "\(lowerUUID)-\(validHash).draft.json",
            "\(lowerUUID)..draft.json",
            "\(lowerUUID).short.draft.json",
            ".draft.\(lowerUUID).tmp",
            "notes.txt",
            "random.draft.json"
        ]

        for malformed in malformedNames {
            XCTAssertNil(
                EditorDraftStore.parseCanonicalDraftFileName(malformed),
                "Expected malformed filename to be rejected: \(malformed)"
            )
        }
    }

    // MARK: - 2. Confirmed Removal: Corrupt/Oversized Slots, Malformed Names & Retained Libraries

    func testPurgeLibraryCleansValidCorruptAndOversizedCanonicalSlotsWithoutTouchingMalformedOrRetainedFiles() async throws {
        let workspace = try makeTempWorkspace(prefix: "DraftPurgeConfirmed")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL, maxDraftFileBytes: 4_096)

        let libRemoved = UUID()
        let libRetained = UUID()

        // Missing Drafts directory is a clean no-op.
        let missingRemovedCount = try await store.purgeLibrary(libRemoved)
        XCTAssertEqual(missingRemovedCount, 0)
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(store.draftsDirectoryURL))

        // Seed valid drafts for both libraries.
        let removedDoc = DocumentID(libraryID: libRemoved, relativePath: "removed.md")
        let retainedDoc = DocumentID(libraryID: libRetained, relativePath: "private/journal.md")
        let removedDraft = EditorDraft(
            documentID: removedDoc,
            baseRawData: Data("# Removed\n\nBase\n".utf8),
            editedText: "# Removed\n\nEdited\n",
            version: 2
        )
        let retainedDraft = EditorDraft(
            documentID: retainedDoc,
            baseRawData: Data("# Private\n\nSecret\n".utf8),
            editedText: "# Private\n\nSecret edit\n",
            version: 1
        )
        _ = try await store.save(removedDraft)
        _ = try await store.save(retainedDraft)

        let draftsDir = store.draftsDirectoryURL

        // Seed corrupt JSON, empty, oversized, and unsupported-schema canonical slots for libRemoved.
        let corruptRemovedURL = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libRemoved, seed: "corrupt"),
            isDirectory: false
        )
        try Data("{not valid json".utf8).write(to: corruptRemovedURL)

        let emptyRemovedURL = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libRemoved, seed: "empty"),
            isDirectory: false
        )
        try Data().write(to: emptyRemovedURL)

        let oversizedRemovedURL = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libRemoved, seed: "oversized"),
            isDirectory: false
        )
        try Data(repeating: 0x61, count: store.maxDraftFileBytes + 512).write(to: oversizedRemovedURL)

        let futureSchemaRemovedURL = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libRemoved, seed: "future-schema"),
            isDirectory: false
        )
        try Data(#"{"schemaVersion":999,"version":1}"#.utf8).write(to: futureSchemaRemovedURL)

        // Seed a corrupt canonical slot for libRetained (must stay untouched).
        let corruptRetainedURL = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libRetained, seed: "corrupt-retained"),
            isDirectory: false
        )
        let corruptRetainedBytes = Data("{retained-corrupt".utf8)
        try corruptRetainedBytes.write(to: corruptRetainedURL)

        // Seed malformed same-prefix filenames, temp files, unrecognized files, and same-prefix dirs.
        let lowerRemoved = libRemoved.uuidString.lowercased()
        let validHash = canonicalHash(for: "malformed-seed")
        let preservedFiles: [(URL, Data)] = [
            (draftsDir.appendingPathComponent("\(lowerRemoved).short.draft.json"), Data("short".utf8)),
            (draftsDir.appendingPathComponent("\(lowerRemoved).\(validHash.uppercased()).draft.json"), Data("upper".utf8)),
            (draftsDir.appendingPathComponent("\(lowerRemoved).\(validHash).draft.json.bak"), Data("bak".utf8)),
            (draftsDir.appendingPathComponent(".\(lowerRemoved).\(validHash).draft.json"), Data("hidden".utf8)),
            (draftsDir.appendingPathComponent(".draft.\(UUID().uuidString).tmp"), Data("temp".utf8)),
            (draftsDir.appendingPathComponent("unrecognized-notes.txt"), Data("keep".utf8))
        ]
        for (url, bytes) in preservedFiles {
            try bytes.write(to: url)
        }

        let samePrefixDir = draftsDir.appendingPathComponent("\(lowerRemoved).subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: samePrefixDir, withIntermediateDirectories: true)
        let nestedInsideDir = samePrefixDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libRemoved, seed: "nested"),
            isDirectory: false
        )
        let nestedBytes = Data("nested-keep".utf8)
        try nestedBytes.write(to: nestedInsideDir)

        // Purge libRemoved.
        let purgedCount = try await store.purgeLibrary(libRemoved)
        XCTAssertEqual(purgedCount, 5)

        // All owned canonical regular slots for libRemoved are gone.
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(store.draftFileURL(for: removedDoc)))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(corruptRemovedURL))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(emptyRemovedURL))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(oversizedRemovedURL))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(futureSchemaRemovedURL))

        // Retained private drafts (valid & corrupt) remain completely untouched.
        let loadedRetained = await store.loadDraft(for: retainedDoc)
        XCTAssertEqual(loadedRetained, retainedDraft)
        XCTAssertEqual(try Data(contentsOf: corruptRetainedURL), corruptRetainedBytes)

        // Malformed same-prefix files, temp files, unrecognized files, and subdirs stay untouched.
        for (url, expectedBytes) in preservedFiles {
            XCTAssertEqual(try Data(contentsOf: url), expectedBytes, "Expected untouched file: \(url.lastPathComponent)")
        }
        XCTAssertEqual(try Data(contentsOf: nestedInsideDir), nestedBytes)
    }

    // MARK: - 3. Version Floor Preservation for Delayed Writes (Warm & Cold)

    func testPurgeAndPrunePreserveVersionFloorsAcrossWarmAndColdStores() async throws {
        let workspace = try makeTempWorkspace(prefix: "DraftCleanupVersionFloors")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let libWarm = UUID()
        let libColdPurge = UUID()
        let libColdPrune = UUID()
        let libRetained = UUID()

        let docWarm = DocumentID(libraryID: libWarm, relativePath: "warm.md")
        let docColdPurge = DocumentID(libraryID: libColdPurge, relativePath: "cold-purge.md")
        let docColdPrune = DocumentID(libraryID: libColdPrune, relativePath: "cold-prune.md")
        let docRetained = DocumentID(libraryID: libRetained, relativePath: "retained.md")
        let baseRaw = Data("# Doc\n\nBody\n".utf8)

        let warmStore = EditorDraftStore(stateURL: stateURL)
        _ = try await warmStore.save(
            EditorDraft(documentID: docWarm, baseRawData: baseRaw, editedText: "warm v3", version: 3)
        )
        _ = try await warmStore.save(
            EditorDraft(documentID: docColdPurge, baseRawData: baseRaw, editedText: "cold purge v7", version: 7)
        )
        _ = try await warmStore.save(
            EditorDraft(documentID: docColdPrune, baseRawData: baseRaw, editedText: "cold prune v5", version: 5)
        )
        _ = try await warmStore.save(
            EditorDraft(documentID: docRetained, baseRawData: baseRaw, editedText: "retained v1", version: 1)
        )

        // Warm purge uses cached summary (0 reads/decodes) and keeps version floor = 3.
        await warmStore.resetStorageMetricsForTesting()
        let warmPurged = try await warmStore.purgeLibrary(libWarm)
        XCTAssertEqual(warmPurged, 1)
        let warmMetrics = await warmStore.storageMetrics
        XCTAssertEqual(warmMetrics.draftFileReads, 0)
        XCTAssertEqual(warmMetrics.draftJSONDecodes, 0)
        XCTAssertEqual(warmMetrics.baseSHA256Hashes, 0)

        let delayedWarmV2 = try await warmStore.save(
            EditorDraft(documentID: docWarm, baseRawData: baseRaw, editedText: "stale v2", version: 2)
        )
        let delayedWarmV3 = try await warmStore.save(
            EditorDraft(documentID: docWarm, baseRawData: baseRaw, editedText: "stale v3", version: 3)
        )
        XCTAssertEqual(delayedWarmV2, .ignoredStale(currentVersion: 3))
        XCTAssertEqual(delayedWarmV3, .ignoredStale(currentVersion: 3))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(warmStore.draftFileURL(for: docWarm)))

        // Cold purge extracts lightweight version floor = 7 without SHA-256 hashing baseRawData.
        let coldPurgeStore = EditorDraftStore(stateURL: stateURL)
        let coldPurged = try await coldPurgeStore.purgeLibrary(libColdPurge)
        XCTAssertEqual(coldPurged, 1)
        let coldPurgeMetrics = await coldPurgeStore.storageMetrics
        XCTAssertEqual(coldPurgeMetrics.draftFileReads, 1)
        XCTAssertEqual(coldPurgeMetrics.draftJSONDecodes, 1)
        XCTAssertEqual(coldPurgeMetrics.baseSHA256Hashes, 0)

        let delayedColdPurgeV7 = try await coldPurgeStore.save(
            EditorDraft(documentID: docColdPurge, baseRawData: baseRaw, editedText: "stale v7", version: 7)
        )
        XCTAssertEqual(delayedColdPurgeV7, .ignoredStale(currentVersion: 7))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(coldPurgeStore.draftFileURL(for: docColdPurge)))

        // Cold prune extracts lightweight version floor = 5 while leaving retained draft untouched.
        let coldPruneStore = EditorDraftStore(stateURL: stateURL)
        let coldPruned = try await coldPruneStore.pruneLibraries(keeping: [libRetained])
        XCTAssertEqual(coldPruned, 1)
        let coldPruneMetrics = await coldPruneStore.storageMetrics
        XCTAssertEqual(coldPruneMetrics.draftFileReads, 1)
        XCTAssertEqual(coldPruneMetrics.draftJSONDecodes, 1)
        XCTAssertEqual(coldPruneMetrics.baseSHA256Hashes, 0)

        let delayedColdPruneV4 = try await coldPruneStore.save(
            EditorDraft(documentID: docColdPrune, baseRawData: baseRaw, editedText: "stale v4", version: 4)
        )
        let delayedColdPruneV5 = try await coldPruneStore.save(
            EditorDraft(documentID: docColdPrune, baseRawData: baseRaw, editedText: "stale v5", version: 5)
        )
        XCTAssertEqual(delayedColdPruneV4, .ignoredStale(currentVersion: 5))
        XCTAssertEqual(delayedColdPruneV5, .ignoredStale(currentVersion: 5))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(coldPruneStore.draftFileURL(for: docColdPrune)))

        let retainedAfterPrune = await coldPruneStore.loadDraft(for: docRetained)
        XCTAssertEqual(retainedAfterPrune?.editedText, "retained v1")
    }

    // MARK: - 4. Authoritative Prune Bounded Work & Retained Private Draft Isolation

    func testPruneLibrariesSkipsRetainedPrivateDraftsBeforeAnyReadOrBodyDecode() async throws {
        let workspace = try makeTempWorkspace(prefix: "DraftPruneBoundedWork")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let seedStore = EditorDraftStore(stateURL: stateURL, maxDraftFileBytes: 8 * 1024 * 1024)

        let libPrivateA = UUID()
        let libPrivateB = UUID()
        let libOffline = UUID()
        let libOrphan = UUID()

        let twoMiBText = String(repeating: "Retained private paragraph with context.\n", count: 50_000)
        let twoMiBRaw = Data(twoMiBText.utf8)
        let twoMiBSHA = DocumentRevisionHasher.sha256Hex(data: twoMiBRaw)
        let profile = try XCTUnwrap(SourceTextCodec.decode(twoMiBRaw)).profile

        let docA = DocumentID(libraryID: libPrivateA, relativePath: "private-a.md")
        let docB = DocumentID(libraryID: libPrivateB, relativePath: "private-b.md")
        let docOffline = DocumentID(libraryID: libOffline, relativePath: "offline.md")

        for doc in [docA, docB, docOffline] {
            _ = try await seedStore.save(
                EditorDraft(
                    documentID: doc,
                    baseRawData: twoMiBRaw,
                    baseRevision: twoMiBSHA,
                    encodingProfile: profile,
                    editedText: twoMiBText + "\nPrivate local edit\n",
                    version: 1
                )
            )
        }

        // Also place a corrupt canonical slot in a retained library (must never be touched or read).
        let retainedCorruptURL = seedStore.draftsDirectoryURL.appendingPathComponent(
            canonicalSlotFileName(libraryID: libPrivateA, seed: "retained-corrupt"),
            isDirectory: false
        )
        try Data("{corrupt-retained".utf8).write(to: retainedCorruptURL)

        let keptIDs: Set<UUID> = [libPrivateA, libPrivateB, libOffline]

        // Steady-state authoritative startup with zero orphaned drafts: ZERO file reads/decodes/hashes!
        let steadyColdStore = EditorDraftStore(stateURL: stateURL, maxDraftFileBytes: 8 * 1024 * 1024)
        let steadyPruned = try await steadyColdStore.pruneLibraries(keeping: keptIDs)
        XCTAssertEqual(steadyPruned, 0)
        let steadyMetrics = await steadyColdStore.storageMetrics
        XCTAssertEqual(steadyMetrics.draftFileReads, 0)
        XCTAssertEqual(steadyMetrics.draftJSONDecodes, 0)
        XCTAssertEqual(steadyMetrics.baseSHA256Hashes, 0)

        // Seed 1 valid orphan draft, 1 oversized orphan canonical slot, and 1 malformed orphan filename.
        let orphanDoc = DocumentID(libraryID: libOrphan, relativePath: "orphan.md")
        _ = try await seedStore.save(
            EditorDraft(
                documentID: orphanDoc,
                baseRawData: Data("# Orphan\n".utf8),
                editedText: "# Orphan edited\n",
                version: 4
            )
        )

        let oversizedOrphanURL = seedStore.draftsDirectoryURL.appendingPathComponent(
            canonicalSlotFileName(libraryID: libOrphan, seed: "oversized-orphan"),
            isDirectory: false
        )
        try Data(repeating: 0x7A, count: 16_384).write(to: oversizedOrphanURL)

        let malformedOrphanURL = seedStore.draftsDirectoryURL.appendingPathComponent(
            "\(libOrphan.uuidString.lowercased()).not-a-sha256.draft.json",
            isDirectory: false
        )
        try Data("keep-malformed".utf8).write(to: malformedOrphanURL)

        // Also seed a mismatched canonical slot under libOrphan whose JSON header claims libPrivateA.
        let mismatchedClaimURL = seedStore.draftsDirectoryURL.appendingPathComponent(
            canonicalSlotFileName(libraryID: libOrphan, seed: "mismatched-retained-claim"),
            isDirectory: false
        )
        let mismatchedJSON = """
        {"schemaVersion":1,"documentID":{"libraryID":"\(libPrivateA.uuidString)","relativePath":"private-a.md"},"version":1}
        """
        try Data(mismatchedJSON.utf8).write(to: mismatchedClaimURL)

        // Cold startup prune with maxDraftFileBytes = 8_192 (so oversizedOrphanURL > limit and skipped without reading).
        let pruneColdStore = EditorDraftStore(stateURL: stateURL, maxDraftFileBytes: 8_192)
        let prunedCount = try await pruneColdStore.pruneLibraries(keeping: keptIDs)
        XCTAssertEqual(prunedCount, 2)

        // Bounded work: 0 reads on all 3 retained 2 MiB drafts, 0 reads on retained corrupt slot,
        // 0 reads on oversized orphan, 0 reads on malformed filename; only the 2 small orphan slots were probed,
        // with 0 SHA-256 base hashes!
        let pruneMetrics = await pruneColdStore.storageMetrics
        XCTAssertEqual(pruneMetrics.draftFileReads, 2)
        XCTAssertEqual(pruneMetrics.draftJSONDecodes, 2)
        XCTAssertEqual(pruneMetrics.baseSHA256Hashes, 0)

        // Orphan valid + oversized slots were removed; malformed + retained-claim mismatch + all retained files preserved.
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(pruneColdStore.draftFileURL(for: orphanDoc)))
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(oversizedOrphanURL))
        XCTAssertTrue(pathExistsIgnoringSymlinkTarget(malformedOrphanURL))
        XCTAssertTrue(pathExistsIgnoringSymlinkTarget(mismatchedClaimURL))
        XCTAssertTrue(pathExistsIgnoringSymlinkTarget(retainedCorruptURL))

        let verifyStore = EditorDraftStore(stateURL: stateURL, maxDraftFileBytes: 8 * 1024 * 1024)
        for doc in [docA, docB, docOffline] {
            let loaded = await verifyStore.loadDraft(for: doc)
            XCTAssertEqual(loaded?.documentID, doc)
            XCTAssertEqual(loaded?.baseRevision, twoMiBSHA)
        }
    }

    // MARK: - 5. Symlinked Drafts Directory & Non-Directory Rejection (No Traversal)

    func testCleanupRejectsSymlinkedOrNonDirectoryDraftsPathWithoutTraversal() async throws {
        let workspace = try makeTempWorkspace(prefix: "DraftCleanupUnsafeDir")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        let externalDir = workspace.appendingPathComponent("ExternalTarget", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)

        let libRemoved = UUID()
        let libRetained = UUID()
        let externalSlot = externalDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libRemoved, seed: "victim"),
            isDirectory: false
        )
        let victimBytes = Data("must-not-be-unlinked".utf8)
        try victimBytes.write(to: externalSlot)

        let stateURL = appSupport.appendingPathComponent("state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        // 1. Drafts path is a symlink to ExternalTarget -> must fail closed and never touch externalSlot.
        try FileManager.default.createSymbolicLink(at: store.draftsDirectoryURL, withDestinationURL: externalDir)

        do {
            _ = try await store.purgeLibrary(libRemoved)
            XCTFail("Expected unsafeStorageDirectory when Drafts dir is a symlink")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .unsafeStorageDirectory(path: store.draftsDirectoryURL.path))
        }

        do {
            _ = try await store.pruneLibraries(keeping: [libRetained])
            XCTFail("Expected unsafeStorageDirectory on prune when Drafts dir is a symlink")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .unsafeStorageDirectory(path: store.draftsDirectoryURL.path))
        }
        XCTAssertEqual(try Data(contentsOf: externalSlot), victimBytes)

        // 2. Drafts path is a regular file -> must fail closed with unsafeStorageDirectory.
        try FileManager.default.removeItem(at: store.draftsDirectoryURL)
        try Data("not-a-dir".utf8).write(to: store.draftsDirectoryURL)

        do {
            _ = try await store.purgeLibrary(libRemoved)
            XCTFail("Expected unsafeStorageDirectory when Drafts path is a regular file")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .unsafeStorageDirectory(path: store.draftsDirectoryURL.path))
        }

        do {
            _ = try await store.pruneLibraries(keeping: [libRetained])
            XCTFail("Expected unsafeStorageDirectory on prune when Drafts path is a regular file")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .unsafeStorageDirectory(path: store.draftsDirectoryURL.path))
        }
    }

    // MARK: - 6. Canonical Symlink & Directory Slots Inside Real Drafts Dir

    func testCleanupLeavesCanonicalSymlinkAndDirectorySlotsUntouchedWhileCleaningRegularSiblingsAndSurfacingError() async throws {
        let workspace = try makeTempWorkspace(prefix: "DraftCleanupUnsafeSlots")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)
        let draftsDir = store.draftsDirectoryURL

        let libPurge = UUID()
        let libPrune = UUID()
        let libRetained = UUID()

        // Seed valid regular drafts for purge target, prune target, and retained library.
        let purgeRegularDoc = DocumentID(libraryID: libPurge, relativePath: "regular-purge.md")
        let pruneRegularDoc = DocumentID(libraryID: libPrune, relativePath: "regular-prune.md")
        let retainedDoc = DocumentID(libraryID: libRetained, relativePath: "retained.md")
        let baseRaw = Data("# Note\n".utf8)

        _ = try await store.save(EditorDraft(documentID: purgeRegularDoc, baseRawData: baseRaw, editedText: "A", version: 1))
        _ = try await store.save(EditorDraft(documentID: pruneRegularDoc, baseRawData: baseRaw, editedText: "B", version: 1))
        _ = try await store.save(EditorDraft(documentID: retainedDoc, baseRawData: baseRaw, editedText: "Keep", version: 1))

        let outsideTarget = workspace.appendingPathComponent("outside-secret.md", isDirectory: false)
        let outsideBytes = Data("do-not-delete".utf8)
        try outsideBytes.write(to: outsideTarget)

        // Canonical-named symlink and canonical-named directory for libPurge.
        let purgeSymlinkSlot = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libPurge, seed: "symlink-slot"),
            isDirectory: false
        )
        try FileManager.default.createSymbolicLink(at: purgeSymlinkSlot, withDestinationURL: outsideTarget)

        let purgeDirSlot = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libPurge, seed: "dir-slot"),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: purgeDirSlot, withIntermediateDirectories: true)
        let purgeNestedFile = purgeDirSlot.appendingPathComponent("nested.md", isDirectory: false)
        try Data("nested-purge".utf8).write(to: purgeNestedFile)

        do {
            _ = try await store.purgeLibrary(libPurge)
            XCTFail("Expected unsafeTargetFile when canonical symlink/directory slots exist")
        } catch let error as EditorDraftStoreError {
            if case .unsafeTargetFile(let path) = error {
                XCTAssertTrue(path == purgeSymlinkSlot.path || path == purgeDirSlot.path)
            } else {
                XCTFail("Expected unsafeTargetFile, got \(error)")
            }
        }

        // Regular sibling was cleaned, while symlink, external target, directory, and nested file remain untouched.
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(store.draftFileURL(for: purgeRegularDoc)))
        XCTAssertTrue(isSymlink(purgeSymlinkSlot))
        XCTAssertEqual(try Data(contentsOf: outsideTarget), outsideBytes)
        XCTAssertEqual(try Data(contentsOf: purgeNestedFile), Data("nested-purge".utf8))

        // Remove libPurge unsafe fixtures so pruneLibraries test isolates libPrune.
        try FileManager.default.removeItem(at: purgeSymlinkSlot)
        try FileManager.default.removeItem(at: purgeDirSlot)

        // Canonical-named symlink and canonical-named directory for libPrune.
        let pruneSymlinkSlot = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libPrune, seed: "prune-symlink"),
            isDirectory: false
        )
        try FileManager.default.createSymbolicLink(at: pruneSymlinkSlot, withDestinationURL: outsideTarget)

        let pruneDirSlot = draftsDir.appendingPathComponent(
            canonicalSlotFileName(libraryID: libPrune, seed: "prune-dir"),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: pruneDirSlot, withIntermediateDirectories: true)
        let pruneNestedFile = pruneDirSlot.appendingPathComponent("nested-prune.md", isDirectory: false)
        try Data("nested-prune".utf8).write(to: pruneNestedFile)

        do {
            _ = try await store.pruneLibraries(keeping: [libRetained])
            XCTFail("Expected unsafeTargetFile on prune when canonical symlink/directory slots exist")
        } catch let error as EditorDraftStoreError {
            if case .unsafeTargetFile(let path) = error {
                XCTAssertTrue(path == pruneSymlinkSlot.path || path == pruneDirSlot.path)
            } else {
                XCTFail("Expected unsafeTargetFile, got \(error)")
            }
        }

        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(store.draftFileURL(for: pruneRegularDoc)))
        XCTAssertTrue(isSymlink(pruneSymlinkSlot))
        XCTAssertEqual(try Data(contentsOf: outsideTarget), outsideBytes)
        XCTAssertEqual(try Data(contentsOf: pruneNestedFile), Data("nested-prune".utf8))
        let loadedRetained = await store.loadDraft(for: retainedDoc)
        XCTAssertEqual(loadedRetained?.editedText, "Keep")
    }

    // MARK: - 7. Genuine I/O Error Surfacing & Task Cancellation

    func testCleanupSurfacesPermissionErrorsAndHonorsTaskCancellation() async throws {
        let workspace = try makeTempWorkspace(prefix: "DraftCleanupErrorsAndCancel")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libTarget = UUID()
        let libRetained = UUID()
        let targetDoc = DocumentID(libraryID: libTarget, relativePath: "target.md")
        let targetDraft = EditorDraft(
            documentID: targetDoc,
            baseRawData: Data("# Target\n".utf8),
            editedText: "# Target edit\n",
            version: 1
        )
        _ = try await store.save(targetDraft)

        // 1. Pre-cancelled task throws CancellationError before touching disk or reading files.
        let coldStore = EditorDraftStore(stateURL: stateURL)
        let purgeGate = CleanupTestGate()
        let cancelledPurge = Task {
            await purgeGate.wait()
            return try await coldStore.purgeLibrary(libTarget)
        }
        cancelledPurge.cancel()
        await purgeGate.release()
        do {
            _ = try await cancelledPurge.value
            XCTFail("Expected CancellationError from cancelled purgeLibrary task")
        } catch is CancellationError {
            // Expected.
        }

        let pruneGate = CleanupTestGate()
        let cancelledPrune = Task {
            await pruneGate.wait()
            return try await coldStore.pruneLibraries(keeping: [libRetained])
        }
        cancelledPrune.cancel()
        await pruneGate.release()
        do {
            _ = try await cancelledPrune.value
            XCTFail("Expected CancellationError from cancelled pruneLibraries task")
        } catch is CancellationError {
            // Expected.
        }

        let metricsAfterCancel = await coldStore.storageMetrics
        XCTAssertEqual(metricsAfterCancel.draftFileReads, 0)
        XCTAssertEqual(metricsAfterCancel.draftJSONDecodes, 0)
        XCTAssertTrue(pathExistsIgnoringSymlinkTarget(store.draftFileURL(for: targetDoc)))

        // 2. Read-only Drafts directory surfaces persistenceFailed instead of silently succeeding.
        let draftsPath = store.draftsDirectoryURL.path
        XCTAssertEqual(Darwin.chmod(draftsPath, 0o500), 0)
        defer { _ = Darwin.chmod(draftsPath, 0o700) }

        // Only assert permission failure when not running as root (root bypasses POSIX mode 0o500).
        if Darwin.geteuid() != 0 {
            do {
                _ = try await store.purgeLibrary(libTarget)
                XCTFail("Expected persistenceFailed when Drafts directory is read-only")
            } catch let error as EditorDraftStoreError {
                if case .persistenceFailed(let operation, _) = error {
                    XCTAssertEqual(operation, "remove draft file")
                } else {
                    XCTFail("Expected persistenceFailed, got \(error)")
                }
            }
            XCTAssertTrue(pathExistsIgnoringSymlinkTarget(store.draftFileURL(for: targetDoc)))
        }
    }

    // MARK: - 8. Cleanup Recovers Pending Cycle Journals & Syncs Directory

    func testPruneLibrariesRecoversPendingCycleJournalForRetainedLibraryBeforeCleanup() async throws {
        let workspace = try makeTempWorkspace(prefix: "DraftCleanupCycleRecovery")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let preCrashStore = EditorDraftStore(stateURL: stateURL)

        let libRetained = UUID()
        let libOrphan = UUID()
        let baseRaw = Data("# Doc\n\nBody\n".utf8)

        let retainedA = DocumentID(libraryID: libRetained, relativePath: "a.md")
        let retainedB = DocumentID(libraryID: libRetained, relativePath: "b.md")
        let orphanDoc = DocumentID(libraryID: libOrphan, relativePath: "orphan.md")

        _ = try await preCrashStore.save(
            EditorDraft(documentID: retainedA, baseRawData: baseRaw, editedText: "Retained A", version: 1)
        )
        _ = try await preCrashStore.save(
            EditorDraft(documentID: retainedB, baseRawData: baseRaw, editedText: "Retained B", version: 2)
        )
        _ = try await preCrashStore.save(
            EditorDraft(documentID: orphanDoc, baseRawData: baseRaw, editedText: "Orphan", version: 1)
        )

        await preCrashStore.setCycleCrashAfterRenamesForTesting(1)
        do {
            _ = try await preCrashStore.applyRenames([retainedA: retainedB, retainedB: retainedA])
            XCTFail("Expected simulated crash")
        } catch is EditorDraftStoreError {
            // Expected.
        }

        // Cold startup prune removes the orphan library AND recovers both retained cycle drafts cleanly.
        let coldStore = EditorDraftStore(stateURL: stateURL)
        let pruned = try await coldStore.pruneLibraries(keeping: [libRetained])
        XCTAssertEqual(pruned, 1)
        let metrics = await coldStore.storageMetrics
        XCTAssertGreaterThan(metrics.directoryFsyncs, 0)

        let recoveredA = await coldStore.loadDraft(for: retainedA)
        let recoveredB = await coldStore.loadDraft(for: retainedB)
        XCTAssertEqual(recoveredA?.editedText, "Retained B")
        XCTAssertEqual(recoveredB?.editedText, "Retained A")
        XCTAssertFalse(pathExistsIgnoringSymlinkTarget(coldStore.draftFileURL(for: orphanDoc)))
    }
}
