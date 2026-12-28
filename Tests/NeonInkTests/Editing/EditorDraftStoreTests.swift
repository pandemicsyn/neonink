import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class EditorDraftStoreTests: XCTestCase {
    // MARK: - 1. Storage Isolation & Full Round-Trip Persistence

    func testDraftsPersistBesideStateURLOutsideLibrariesAndRoundTripAllFields() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftRoundTrip")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("NotesLibrary", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        let noteURL = libraryRoot.appendingPathComponent("plan.md", isDirectory: false)
        let baseRaw = Data(SourceTextCodec.utf8BOM) + Data("# Migration\r\n\r\ncafe\u{0301}  \r\nDraft body".utf8)
        try baseRaw.write(to: noteURL, options: .atomic)
        let libraryBefore = try snapshotDirectoryInventory(at: libraryRoot)

        let stateURL = workspace.appendingPathComponent("AppSupport/NeonInk/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        XCTAssertEqual(
            store.draftsDirectoryURL,
            stateURL.deletingLastPathComponent().appendingPathComponent("Drafts", isDirectory: true).standardizedFileURL
        )
        XCTAssertFalse(store.draftsDirectoryURL.path.hasPrefix(libraryRoot.path))

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "plan.md")
        let decoded = try XCTUnwrap(SourceTextCodec.decode(baseRaw))
        let createdAt = Date(timeIntervalSince1970: 1_750_000_000.125)
        let updatedAt = Date(timeIntervalSince1970: 1_750_000_042.5)
        let fsID = FilesystemIdentity(systemNumber: 16_777_220, fileNumber: 987_654)

        let draft = EditorDraft(
            documentID: docID,
            baseRawData: baseRaw,
            encodingProfile: decoded.profile,
            editedText: "# Migration\n\ncafe\u{0301}  \nDraft body updated",
            selection: EditorSelection(location: 24, length: 7),
            version: 1,
            createdAt: createdAt,
            updatedAt: updatedAt,
            baseFilesystemIdentity: fsID
        )

        let saveOutcome = try await store.save(draft)
        XCTAssertEqual(saveOutcome, .saved(draft))

        // Simulate app relaunch with a fresh actor pointing at the same stateURL.
        let relaunchedStore = EditorDraftStore(stateURL: stateURL)
        let loadResult = await relaunchedStore.loadResult(for: docID)
        XCTAssertEqual(loadResult, .loaded(draft))

        let loadedOptional = await relaunchedStore.loadDraft(for: docID)
        let loaded = try XCTUnwrap(loadedOptional)
        XCTAssertEqual(loaded.baseRawData, baseRaw)
        XCTAssertEqual(loaded.baseRevision, DocumentRevisionHasher.sha256Hex(data: baseRaw))
        XCTAssertEqual(loaded.encodingProfile, decoded.profile)
        XCTAssertEqual(loaded.editedText, draft.editedText)
        XCTAssertEqual(loaded.selection, EditorSelection(location: 24, length: 7))
        XCTAssertEqual(loaded.version, 1)
        XCTAssertEqual(loaded.createdAt, createdAt)
        XCTAssertEqual(loaded.updatedAt, updatedAt)
        XCTAssertEqual(loaded.baseFilesystemIdentity, fsID)
        let decodedLoadedBase = try XCTUnwrap(SourceTextCodec.decode(loaded.baseRawData))
        XCTAssertEqual(decodedLoadedBase.editorText, decoded.editorText)
        XCTAssertFalse(SourceTextCodec.utf8BytesEqual(loaded.editedText, decodedLoadedBase.editorText))

        // Verify re-encoding from the recovered draft preserves BOM, CRLF, NFD, trailing spaces, and no EOF newline.
        let expectedEncoded = Data(SourceTextCodec.utf8BOM)
            + Data("# Migration\r\n\r\ncafe\u{0301}  \r\nDraft body updated".utf8)
        let reencoded = SourceTextCodec.encode(
            editedText: loaded.editedText,
            baseEditorText: decodedLoadedBase.editorText,
            baseRawData: loaded.baseRawData,
            profile: loaded.encodingProfile
        )
        XCTAssertEqual(reencoded, expectedEncoded)

        // Verify no temporary files left behind and user library stayed completely untouched.
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.draftsDirectoryURL.path)
        XCTAssertEqual(entries.count, 1)
        XCTAssertTrue(entries[0].hasSuffix(".draft.json"))
        XCTAssertEqual(try snapshotDirectoryInventory(at: libraryRoot), libraryBefore)
    }

    func testLibraryInventoryNoticesFoldersAndLinksWithoutFileBytes() throws {
        let library = try makeAutoCleaningTempDirectory(prefix: "LibraryInventory")
        let empty = try snapshotDirectoryInventory(at: library)
        XCTAssertTrue(empty.isEmpty)
        try FileManager.default.createDirectory(at: library.appendingPathComponent(".neonink"), withIntermediateDirectories: false)
        let folder = try snapshotDirectoryInventory(at: library)
        XCTAssertEqual(Set(folder.keys), [".neonink"])
        try FileManager.default.createSymbolicLink(
            at: library.appendingPathComponent("link"), withDestinationURL: library.appendingPathComponent("missing")
        )
        try FileManager.default.createSymbolicLink(
            at: library.appendingPathComponent(".neonink/child"), withDestinationURL: library.appendingPathComponent("missing")
        )
        let linked = try snapshotDirectoryInventory(at: library)
        XCTAssertEqual(Set(linked.keys), [".neonink", "link", ".neonink/child"])
        XCTAssertEqual(linked["link"], linked[".neonink/child"])
    }

    /// Names written by 1.0.0-beta.9: SHA-256 of the uppercase UUID, a NUL and the path exactly as spelled.
    /// Kept as literals so the current naming code can't move them.
    private enum BetaSlot {
        static let libraryID = UUID(uuidString: "A1B2C3D4-E5F6-4A7B-8C9D-0E1F2A3B4C5D")
        /// The folder is precomposed and the file name decomposed.
        static let mixedPath = "R\u{E9}sum\u{E9}/cafe\u{301}.md"
        static let mixedName = "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d.5b2b0ad1a8a41de58ac7d6d6622ba518645cc55bd7740c175d3083754d9dab42.draft.json"
        static let swapPath = "swap/cafe\u{301}.md"
        static let swapName = "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d.5b462699d82ab21331e0fed6d908f9693357d5b481d205e83fb1290d0f48dd94.draft.json"
    }

    func testEquivalentSpellingsMigrateBetaDraftWithoutChangingTheStoredPath() async throws {
        let root = try makeTempDirectory(prefix: "DraftUnicode")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let id = DocumentID(libraryID: try XCTUnwrap(BetaSlot.libraryID), relativePath: "Résumé/café.md")
        let old = DocumentID(libraryID: id.libraryID, relativePath: BetaSlot.mixedPath)
        let identity = FilesystemIdentity(systemNumber: 1, fileNumber: 42)
        let draft = EditorDraft(documentID: old, baseRawData: Data(), editedText: "Unsaved", version: 4, baseFilesystemIdentity: identity)
        try await store.save(draft)
        let canonical = store.draftFileURL(for: id)
        XCTAssertEqual(canonical, store.draftFileURL(for: old))
        XCTAssertNotEqual(canonical, store.draftFileURL(for: DocumentID(libraryID: id.libraryID, relativePath: "Résumé/Café.md")))
        let beta = store.draftsDirectoryURL.appendingPathComponent(BetaSlot.mixedName)
        try FileManager.default.moveItem(at: canonical, to: beta)

        let reopened = EditorDraftStore(stateURL: state)
        let outcome = await reopened.restoreOutcome(for: id, currentDiskRevision: draft.baseRevision, currentFilesystemIdentity: identity)
        guard case .found(let recovered, .matchesBase) = outcome else { return XCTFail("Missing beta draft") }
        XCTAssertEqual(recovered, draft)
        XCTAssertEqual(Array(recovered.documentID.relativePath.utf8), Array(old.relativePath.utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: beta.path))
        let newer = EditorDraft(documentID: id, baseRawData: Data(), editedText: "Edited", version: 5, baseFilesystemIdentity: identity)
        let saved = try await reopened.saveEditorDraft(newer, ownedVersion: 4)
        XCTAssertEqual(saved, .saved(newer))
        let stale = try await reopened.discard(for: old, upToVersion: 4)
        XCTAssertEqual(stale, .ignoredStale(currentVersion: 5))
        let discarded = try await reopened.discard(for: old, upToVersion: 5)
        XCTAssertEqual(discarded, .discarded(previousVersion: 5))
        let missing = await EditorDraftStore(stateURL: state).loadResult(for: id)
        XCTAssertEqual(missing, .missing)
    }

    func testRecoveryComparesLiveFilesAndLeavesUnsafeBetaSlotsUntouched() async throws {
        let root = try makeTempDirectory(prefix: "DraftUnicodeSafety")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        let id = DocumentID(libraryID: library.id, relativePath: "café.md")
        let other = DocumentID(libraryID: library.id, relativePath: "other.md")
        let file = folder.appendingPathComponent(id.relativePath)
        try Data("Original".utf8).write(to: file)
        try Data("Original".utf8).write(to: folder.appendingPathComponent(other.relativePath))
        // Exercise the two-inode check even on volumes that alias equivalent spellings.
        XCTAssertTrue(EditorDraftStore.distinctFiles(id, other, in: library))
        let store = EditorDraftStore(stateURL: root.appendingPathComponent("state.json"))
        let old = DocumentID(libraryID: library.id, relativePath: "cafe\u{301}.md")
        try FileManager.default.createDirectory(at: store.draftsDirectoryURL, withIntermediateDirectories: true)
        let beta = store.draftsDirectoryURL.appendingPathComponent(EditorDraftStore.betaFileName(for: old))
        try FileManager.default.createSymbolicLink(at: beta, withDestinationURL: file)
        let result = await store.loadResult(for: id)
        XCTAssertEqual(result, .invalid(.ambiguousDocument))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.draftFileURL(for: id).path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: beta.path), file.path)
        XCTAssertEqual(try Data(contentsOf: file), Data("Original".utf8))
    }

    func testCorruptBetaSlotCanBeDiscardedBeforeEditing() async throws {
        let root = try makeTempDirectory(prefix: "DraftUnicodeCorrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EditorDraftStore(stateURL: root.appendingPathComponent("state.json"))
        let id = DocumentID(libraryID: UUID(), relativePath: "café.md")
        let old = DocumentID(libraryID: id.libraryID, relativePath: "cafe\u{301}.md")
        try FileManager.default.createDirectory(at: store.draftsDirectoryURL, withIntermediateDirectories: true)
        let beta = store.draftsDirectoryURL.appendingPathComponent(EditorDraftStore.betaFileName(for: old))
        try Data("{".utf8).write(to: beta)
        let result = await store.loadResult(for: id)
        XCTAssertEqual(result, .invalid(.corruptedJSON))
        let discarded = try await store.discard(for: id)
        XCTAssertEqual(discarded, .discarded(previousVersion: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: beta.path))
        let draft = EditorDraft(documentID: id, baseRawData: Data(), editedText: "New")
        let saved = try await store.save(draft)
        XCTAssertEqual(saved, .saved(draft))
    }

    func testCompetingUnicodeSlotsBlockRecoverySaveAndDiscard() async throws {
        let root = try makeTempDirectory(prefix: "DraftUnicodeCollision")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = EditorDraftStore(stateURL: root.appendingPathComponent("state.json"))
        let id = DocumentID(libraryID: UUID(), relativePath: "café.md")
        let old = DocumentID(libraryID: id.libraryID, relativePath: "cafe\u{301}.md")
        let draft = EditorDraft(documentID: old, baseRawData: Data(), editedText: "First")
        try await store.save(draft)
        let canonical = store.draftFileURL(for: id)
        let beta = store.draftsDirectoryURL.appendingPathComponent(EditorDraftStore.betaFileName(for: old))
        try FileManager.default.moveItem(at: canonical, to: beta)
        let other = EditorDraft(documentID: id, baseRawData: Data(), editedText: "Second", version: 2)
        try JSONEncoder().encode(other).write(to: canonical)
        let before = try directorySnapshot(at: store.draftsDirectoryURL)
        let result = await store.loadResult(for: id)
        XCTAssertEqual(result, .invalid(.ambiguousDocument))
        do {
            try await store.save(other)
            XCTFail("Overwrote competing edits")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.ambiguousDocument))
        }
        do {
            try await store.discard(for: old)
            XCTFail("Discarded competing edits")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.ambiguousDocument))
        }
        XCTAssertEqual(try directorySnapshot(at: store.draftsDirectoryURL), before)
    }

    // MARK: - 2. Stale Save & Stale Delete Prevention

    func testStaleSavesAndStaleDiscardsAreRejectedAcrossOrderingAndRelaunch() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftVersioning")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let docID = DocumentID(libraryID: UUID(), relativePath: "notes/spec.md")
        let baseRaw = Data("# Spec\n\nOriginal\n".utf8)

        let v1 = EditorDraft(documentID: docID, baseRawData: baseRaw, editedText: "# Spec\n\nV1\n", version: 1)
        let v2 = EditorDraft(documentID: docID, baseRawData: baseRaw, editedText: "# Spec\n\nV2\n", version: 2)
        let v3 = EditorDraft(documentID: docID, baseRawData: baseRaw, editedText: "# Spec\n\nV3\n", version: 3)

        let saveV1 = try await store.save(v1)
        XCTAssertEqual(saveV1, .saved(v1))
        let saveV2 = try await store.save(v2)
        XCTAssertEqual(saveV2, .saved(v2))

        // Delayed v1 and duplicate v2 must not overwrite v2.
        let lateSaveV1 = try await store.save(v1)
        XCTAssertEqual(lateSaveV1, .ignoredStale(currentVersion: 2))
        let dupSaveV2 = try await store.save(v2)
        XCTAssertEqual(dupSaveV2, .ignoredStale(currentVersion: 2))
        let afterStaleSaves = await store.loadDraft(for: docID)
        XCTAssertEqual(afterStaleSaves?.editedText, "# Spec\n\nV2\n")

        // Stale discard for v1 must NOT delete v2.
        let staleDiscardV1 = try await store.discard(for: docID, upToVersion: 1)
        XCTAssertEqual(staleDiscardV1, .ignoredStale(currentVersion: 2))
        let afterStaleDiscard = await store.loadDraft(for: docID)
        XCTAssertEqual(afterStaleDiscard?.version, 2)

        // Fresh store instance after relaunch still rejects stale v1/v2 saves against on-disk v2.
        let relaunched = EditorDraftStore(stateURL: stateURL)
        let relaunchSaveV1 = try await relaunched.save(v1)
        XCTAssertEqual(relaunchSaveV1, .ignoredStale(currentVersion: 2))
        let relaunchSaveV2 = try await relaunched.save(v2)
        XCTAssertEqual(relaunchSaveV2, .ignoredStale(currentVersion: 2))
        let nextAfterRelaunch = await relaunched.nextVersion(for: docID)
        XCTAssertEqual(nextAfterRelaunch, 3)

        // Version-guarded discard for v2 removes disk file AND keeps floor at 2 so delayed v2 save cannot resurrect it.
        let discardV2 = try await relaunched.discard(for: docID, upToVersion: 2)
        XCTAssertEqual(discardV2, .discarded(previousVersion: 2))
        let afterDiscardV2 = await relaunched.loadDraft(for: docID)
        XCTAssertNil(afterDiscardV2)
        let resurrectV2 = try await relaunched.save(v2)
        XCTAssertEqual(resurrectV2, .ignoredStale(currentVersion: 2))
        let afterResurrectAttempt = await relaunched.loadDraft(for: docID)
        XCTAssertNil(afterResurrectAttempt)

        // Discard arriving BEFORE an in-flight v3 save also advances the floor and blocks that v3 save.
        let preDiscardV3 = try await relaunched.discard(for: docID, upToVersion: 3)
        XCTAssertEqual(preDiscardV3, .notFound)
        let lateSaveV3 = try await relaunched.save(v3)
        XCTAssertEqual(lateSaveV3, .ignoredStale(currentVersion: 3))
        let afterLateV3 = await relaunched.loadDraft(for: docID)
        XCTAssertNil(afterLateV3)

        // Next monotonic version succeeds cleanly.
        let nextVer = await relaunched.nextVersion(for: docID)
        XCTAssertEqual(nextVer, 4)
        let v4 = EditorDraft(documentID: docID, baseRawData: baseRaw, editedText: "# Spec\n\nV4\n", version: nextVer)
        let saveV4 = try await relaunched.save(v4)
        XCTAssertEqual(saveV4, .saved(v4))
        let loadedV4 = await relaunched.loadDraft(for: docID)
        XCTAssertEqual(loadedV4?.editedText, "# Spec\n\nV4\n")
    }

    // MARK: - 3. Protection From Invalid & Corrupted Records

    func testInvalidDraftsRejectedOnSaveAndCorruptedDiskRecordsHandledFailClosed() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftValidation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL, maxDraftFileBytes: 4_096)

        let libraryID = UUID()
        let docA = DocumentID(libraryID: libraryID, relativePath: "a.md")
        let docB = DocumentID(libraryID: libraryID, relativePath: "b.md")
        let validBase = Data("# Valid\n".utf8)

        // 1. Save-time validation rejects bad SHA, invalid UTF-8 base, version 0, and path traversal.
        let badSHA = EditorDraft(
            documentID: docA,
            baseRawData: validBase,
            baseRevision: String(repeating: "0", count: 64),
            editedText: "# Valid\n",
            version: 1
        )
        do {
            _ = try await store.save(badSHA)
            XCTFail("Expected baseRevisionMismatch error")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.baseRevisionMismatch))
        }

        let invalidUTF8Draft = EditorDraft(
            documentID: docA,
            baseRawData: Data([0xFF, 0xFE, 0x80]),
            editedText: "bad",
            version: 1
        )
        do {
            _ = try await store.save(invalidUTF8Draft)
            XCTFail("Expected invalidBaseUTF8 error")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.invalidBaseUTF8))
        }

        let zeroVersion = EditorDraft(documentID: docA, baseRawData: validBase, editedText: "x", version: 0)
        do {
            _ = try await store.save(zeroVersion)
            XCTFail("Expected invalidVersion error")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.invalidVersion))
        }

        let traversalDoc = DocumentID(libraryID: libraryID, relativePath: "../outside.md")
        let traversalDraft = EditorDraft(documentID: traversalDoc, baseRawData: validBase, editedText: "x", version: 1)
        do {
            _ = try await store.save(traversalDraft)
            XCTFail("Expected invalidDocumentID error")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.invalidDocumentID))
        }

        // Save a valid draft for docA so listDrafts can verify isolation from invalid sibling files.
        let validDraftA = EditorDraft(documentID: docA, baseRawData: validBase, editedText: "# A edited\n", version: 1)
        let savedA = try await store.save(validDraftA)
        XCTAssertEqual(savedA, .saved(validDraftA))

        let docBURL = store.draftFileURL(for: docB)

        // 2. Corrupt JSON on disk.
        try Data("{not valid json".utf8).write(to: docBURL, options: .atomic)
        let corruptLoad = await store.loadResult(for: docB)
        XCTAssertEqual(corruptLoad, .invalid(.corruptedJSON))
        let corruptRestore = await store.restoreOutcome(for: docB, currentDiskRevision: nil)
        XCTAssertEqual(corruptRestore, .invalidRecord(.corruptedJSON))

        // 3. Future unsupported schemaVersion on disk.
        try Data(#"{"schemaVersion":99}"#.utf8).write(to: docBURL, options: .atomic)
        let futureSchemaLoad = await store.loadResult(for: docB)
        XCTAssertEqual(
            futureSchemaLoad,
            .invalid(.unsupportedSchemaVersion(found: 99, supported: EditorDraft.currentSchemaVersion))
        )

        // Version-guarded discard must fail closed on an unreadable/future-schema file.
        do {
            _ = try await store.discard(for: docB, upToVersion: 1)
            XCTFail("Expected version-guarded discard to refuse invalid record")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(
                error,
                .invalidDraft(.unsupportedSchemaVersion(found: 99, supported: EditorDraft.currentSchemaVersion))
            )
        }

        // 4. Swapped file (docA payload placed at docB's slot) -> documentIDMismatch.
        let docAData = try Data(contentsOf: store.draftFileURL(for: docA))
        try docAData.write(to: docBURL, options: .atomic)
        let swappedLoad = await store.loadResult(for: docB)
        XCTAssertEqual(swappedLoad, .invalid(.documentIDMismatch))

        // 5. Tampered baseRevision inside JSON on disk -> baseRevisionMismatch.
        let docBValid = EditorDraft(documentID: docB, baseRawData: validBase, editedText: "# B\n", version: 1)
        let encodedB = try JSONEncoder().encode(docBValid)
        let tamperedJSON = String(decoding: encodedB, as: UTF8.self)
            .replacingOccurrences(of: docBValid.baseRevision, with: String(repeating: "a", count: 64))
        try Data(tamperedJSON.utf8).write(to: docBURL, options: .atomic)
        let tamperedLoad = await store.loadResult(for: docB)
        XCTAssertEqual(tamperedLoad, .invalid(.baseRevisionMismatch))

        // 6. Negative selection in JSON on disk -> corruptedJSON.
        let negativeSelectionJSON = String(decoding: encodedB, as: UTF8.self)
            .replacingOccurrences(of: "\"location\":0", with: "\"location\":-5")
        try Data(negativeSelectionJSON.utf8).write(to: docBURL, options: .atomic)
        let negativeSelectionLoad = await store.loadResult(for: docB)
        XCTAssertEqual(negativeSelectionLoad, .invalid(.corruptedJSON))

        // 7. Oversized draft file -> fileTooLarge.
        try Data(repeating: 0x20, count: 5_000).write(to: docBURL, options: .atomic)
        let oversizedLoad = await store.loadResult(for: docB)
        XCTAssertEqual(
            oversizedLoad,
            .invalid(.fileTooLarge(actualBytes: 5_000, maxBytes: 4_096))
        )

        // Deliberate discard CAN remove a corrupt regular file.
        let deliberateCorruptDiscard = try await store.discard(for: docB)
        XCTAssertEqual(deliberateCorruptDiscard, .discarded(previousVersion: nil))
        let afterCorruptDiscard = await store.loadResult(for: docB)
        XCTAssertEqual(afterCorruptDiscard, .missing)

        // 8. Symlink at draft path -> nonRegularFile on load, unsafeTargetFile on save & discard.
        let outsideFile = workspace.appendingPathComponent("victim.txt", isDirectory: false)
        try Data("do not touch".utf8).write(to: outsideFile, options: .atomic)
        try FileManager.default.createSymbolicLink(at: docBURL, withDestinationURL: outsideFile)

        let symlinkLoad = await store.loadResult(for: docB)
        XCTAssertEqual(symlinkLoad, .invalid(.nonRegularFile))
        do {
            _ = try await store.save(docBValid)
            XCTFail("Expected unsafeTargetFile when draft slot is a symlink")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .unsafeTargetFile(path: docBURL.path))
        }
        do {
            _ = try await store.discard(for: docB)
            XCTFail("Expected unsafeTargetFile when deliberately discarding a symlink")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .unsafeTargetFile(path: docBURL.path))
        }
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("do not touch".utf8))

        // listDrafts skips invalid/symlink files cleanly and returns only valid drafts.
        let listed = await store.listDrafts()
        XCTAssertEqual(listed, [validDraftA])
    }

    // MARK: - 4. Restore on External Changes, Deletion & Deliberate Discard

    func testRestoreDistinguishesCleanBaseExternalChangeDeletionAndDeliberateDiscard() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftExternalChange")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let docID = DocumentID(libraryID: UUID(), relativePath: "docs/rollout.md")
        let baseRaw = Data("# Rollout\n\nStart at 5%.\n".utf8)
        let baseSHA = DocumentRevisionHasher.sha256Hex(data: baseRaw)
        let externalRaw = Data("# Rollout\n\nAgent added rollback steps.\nStart at 5%.\n".utf8)
        let externalSHA = DocumentRevisionHasher.sha256Hex(data: externalRaw)

        let draft = EditorDraft(
            documentID: docID,
            baseRawData: baseRaw,
            editedText: "# Rollout\n\nStart at 10%.\n",
            selection: EditorSelection(location: 23, length: 0),
            version: 1
        )
        let saved = try await store.save(draft)
        XCTAssertEqual(saved, .saved(draft))

        // Unchanged disk revision -> clean restore.
        let cleanOutcome = await store.restoreOutcome(for: docID, currentDiskRevision: baseSHA)
        XCTAssertEqual(cleanOutcome, .found(draft: draft, diskRelation: .matchesBase))

        // External agent edit on disk -> externallyModified while preserving both base bytes and local draft.
        let conflictOutcome = await store.restoreOutcome(for: docID, currentDiskRevision: externalSHA)
        XCTAssertEqual(
            conflictOutcome,
            .found(draft: draft, diskRelation: .externallyModified(currentDiskRevision: externalSHA))
        )

        // File deleted externally -> missingOnDisk with draft still recoverable.
        let deletedOutcome = await store.restoreOutcome(for: docID, currentDiskRevision: nil)
        XCTAssertEqual(deletedOutcome, .found(draft: draft, diskRelation: .missingOnDisk))

        // Deliberate discard clears the draft and blocks stale resurrection of version 1.
        let discarded = try await store.discard(for: docID)
        XCTAssertEqual(discarded, .discarded(previousVersion: 1))
        let afterDiscardOutcome = await store.restoreOutcome(for: docID, currentDiskRevision: externalSHA)
        XCTAssertEqual(afterDiscardOutcome, .none)
        let staleSaveAfterDiscard = try await store.save(draft)
        XCTAssertEqual(staleSaveAfterDiscard, .ignoredStale(currentVersion: 1))
    }

    // MARK: - 5. External Rename Recovery, Relocation, Chains & Swaps

    func testRenameLookupDoesNotRepeatStartupCleanup() async throws {
        let workspace = try makeTempDirectory(prefix: "RenameLookup")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = EditorDraftStore(stateURL: workspace.appendingPathComponent("AppSupport/state.json"))
        let old = DocumentID(libraryID: UUID(), relativePath: "Old.md")
        let new = DocumentID(libraryID: old.libraryID, relativePath: "New.md")
        let identity = FilesystemIdentity(systemNumber: 1, fileNumber: 42)
        let draft = EditorDraft(documentID: old, baseRawData: Data(), editedText: "Edit", version: 1, baseFilesystemIdentity: identity)
        _ = try await store.save(draft)
        let temp = store.draftsDirectoryURL.appendingPathComponent(".draft.\(UUID().uuidString).tmp")
        try Data().write(to: temp)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: temp.path)
        for _ in 0..<2 {
            let outcome = await store.restoreOutcome(for: new, currentDiskRevision: draft.baseRevision, currentFilesystemIdentity: identity)
            XCTAssertEqual(outcome, .foundRenamed(draft: draft, from: old, diskRelation: .matchesBase))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))
    }

    func testRestoreAndRelocateAcrossExternalRenamesChainsSwapsAndConflicts() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let oldID = DocumentID(libraryID: libraryID, relativePath: "drafts/old-name.md")
        let newID = DocumentID(libraryID: libraryID, relativePath: "drafts/new-name.md")
        let fsID = FilesystemIdentity(systemNumber: 1, fileNumber: 4_242)
        let baseRaw = Data("# Title\n\nOriginal\n".utf8)
        let baseSHA = DocumentRevisionHasher.sha256Hex(data: baseRaw)
        let editedDiskSHA = DocumentRevisionHasher.sha256Hex(data: Data("# Title\n\nExternal edit too\n".utf8))

        let draft = EditorDraft(
            documentID: oldID,
            baseRawData: baseRaw,
            editedText: "# Title\n\nLocal edit\n",
            selection: EditorSelection(location: 14, length: 4),
            version: 2,
            baseFilesystemIdentity: fsID
        )
        let initialSave = try await store.save(draft)
        XCTAssertEqual(initialSave, .saved(draft))

        // 1. Explicit renamedFrom lookup (including simultaneous external content edit).
        let explicitRenameOutcome = await store.restoreOutcome(
            for: newID,
            currentDiskRevision: editedDiskSHA,
            renamedFrom: oldID
        )
        XCTAssertEqual(
            explicitRenameOutcome,
            .foundRenamed(
                draft: draft,
                from: oldID,
                diskRelation: .externallyModified(currentDiskRevision: editedDiskSHA)
            )
        )

        // 2. Unambiguous FilesystemIdentity fallback when renamedFrom is unknown.
        let inodeRenameOutcome = await store.restoreOutcome(
            for: newID,
            currentDiskRevision: baseSHA,
            currentFilesystemIdentity: fsID
        )
        XCTAssertEqual(
            inodeRenameOutcome,
            .foundRenamed(draft: draft, from: oldID, diskRelation: .matchesBase)
        )

        // 3. Relocate draft from oldID -> newID atomically; old path removed & stale save blocked.
        let relocateOutcome = try await store.relocateDraft(from: oldID, to: newID)
        guard case .relocated(let relocated) = relocateOutcome else {
            return XCTFail("Expected .relocated, got \(relocateOutcome)")
        }
        XCTAssertEqual(relocated.documentID, newID)
        XCTAssertEqual(relocated.relocatedFrom, oldID)
        XCTAssertEqual(relocated.baseRawData, baseRaw)
        XCTAssertEqual(relocated.baseRevision, baseSHA)
        XCTAssertEqual(relocated.editedText, draft.editedText)
        XCTAssertEqual(relocated.selection, draft.selection)
        XCTAssertEqual(relocated.version, 3)

        let oldAfterRelocate = await store.loadResult(for: oldID)
        XCTAssertEqual(oldAfterRelocate, .missing)
        let newAfterRelocate = await store.loadDraft(for: newID)
        XCTAssertEqual(newAfterRelocate, relocated)
        let staleOldSave = try await store.save(draft)
        XCTAssertEqual(staleOldSave, .ignoredStale(currentVersion: 2))

        // 4. Relocate never overwrites an existing draft at the destination.
        let otherID = DocumentID(libraryID: libraryID, relativePath: "drafts/other.md")
        let otherDraft = EditorDraft(documentID: otherID, baseRawData: baseRaw, editedText: "Other", version: 1)
        let saveOther = try await store.save(otherDraft)
        XCTAssertEqual(saveOther, .saved(otherDraft))
        let conflictRelocate = try await store.relocateDraft(from: otherID, to: newID)
        XCTAssertEqual(conflictRelocate, .destinationAlreadyHasDraft(existing: relocated))
        let loadedOtherAfterConflict = await store.loadDraft(for: otherID)
        XCTAssertEqual(loadedOtherAfterConflict, otherDraft)
        let loadedNewAfterConflict = await store.loadDraft(for: newID)
        XCTAssertEqual(loadedNewAfterConflict, relocated)

        // 5. Batch applyRenames handles chains (A -> B, B -> C) and swaps (X <-> Y) without clobbering.
        let idA = DocumentID(libraryID: libraryID, relativePath: "chain/a.md")
        let idB = DocumentID(libraryID: libraryID, relativePath: "chain/b.md")
        let idC = DocumentID(libraryID: libraryID, relativePath: "chain/c.md")
        let draftA = EditorDraft(documentID: idA, baseRawData: baseRaw, editedText: "From A", version: 1)
        let draftB = EditorDraft(documentID: idB, baseRawData: baseRaw, editedText: "From B", version: 1)
        let saveA = try await store.save(draftA)
        XCTAssertEqual(saveA, .saved(draftA))
        let saveB = try await store.save(draftB)
        XCTAssertEqual(saveB, .saved(draftB))

        let chainOutcomes = try await store.applyRenames([idA: idB, idB: idC])
        if case .relocated(let movedA) = chainOutcomes[idA],
           case .relocated(let movedB) = chainOutcomes[idB] {
            XCTAssertEqual(movedA.documentID, idB)
            XCTAssertEqual(movedA.editedText, "From A")
            XCTAssertEqual(movedB.documentID, idC)
            XCTAssertEqual(movedB.editedText, "From B")
        } else {
            XCTFail("Expected both chain moves to succeed: \(chainOutcomes)")
        }
        let loadedA = await store.loadResult(for: idA)
        let loadedB = await store.loadDraft(for: idB)
        let loadedC = await store.loadDraft(for: idC)
        XCTAssertEqual(loadedA, .missing)
        XCTAssertEqual(loadedB?.editedText, "From A")
        XCTAssertEqual(loadedC?.editedText, "From B")

        let idX = DocumentID(libraryID: libraryID, relativePath: "swap/x.md")
        let idY = DocumentID(libraryID: libraryID, relativePath: "swap/y.md")
        let draftX = EditorDraft(documentID: idX, baseRawData: baseRaw, editedText: "From X", version: 1)
        let draftY = EditorDraft(documentID: idY, baseRawData: baseRaw, editedText: "From Y", version: 2)
        let saveX = try await store.save(draftX)
        XCTAssertEqual(saveX, .saved(draftX))
        let saveY = try await store.save(draftY)
        XCTAssertEqual(saveY, .saved(draftY))

        let swapOutcomes = try await store.applyRenames([idX: idY, idY: idX])
        if case .relocated(let movedX) = swapOutcomes[idX],
           case .relocated(let movedY) = swapOutcomes[idY] {
            XCTAssertEqual(movedX.documentID, idY)
            XCTAssertEqual(movedX.editedText, "From X")
            XCTAssertEqual(movedY.documentID, idX)
            XCTAssertEqual(movedY.editedText, "From Y")
        } else {
            XCTFail("Expected swap moves to succeed: \(swapOutcomes)")
        }
        let loadedYAfterSwap = await store.loadDraft(for: idY)
        let loadedXAfterSwap = await store.loadDraft(for: idX)
        XCTAssertEqual(loadedYAfterSwap?.editedText, "From X")
        XCTAssertEqual(loadedXAfterSwap?.editedText, "From Y")
    }

    // MARK: - 6. Duplicate Targets, Blocked Dependencies & Cycle Rollback

    func testApplyRenamesRejectsDuplicateTargetsAndBlockedDependenciesWithoutMutation() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftDuplicateTargets")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let baseRaw = Data("# Doc\n\nBase\n".utf8)

        // Exact reviewed data-loss topology: a -> b, b -> c, c -> b with drafts at a, b, c.
        let idA = DocumentID(libraryID: libraryID, relativePath: "rho/a.md")
        let idB = DocumentID(libraryID: libraryID, relativePath: "rho/b.md")
        let idC = DocumentID(libraryID: libraryID, relativePath: "rho/c.md")
        let idU = DocumentID(libraryID: libraryID, relativePath: "other/u.md")
        let idV = DocumentID(libraryID: libraryID, relativePath: "other/v.md")

        let draftA = EditorDraft(documentID: idA, baseRawData: baseRaw, editedText: "Draft A", version: 1)
        let draftB = EditorDraft(documentID: idB, baseRawData: baseRaw, editedText: "Draft B", version: 2)
        let draftC = EditorDraft(documentID: idC, baseRawData: baseRaw, editedText: "Draft C", version: 3)
        let draftU = EditorDraft(documentID: idU, baseRawData: baseRaw, editedText: "Draft U", version: 1)

        _ = try await store.save(draftA)
        _ = try await store.save(draftB)
        _ = try await store.save(draftC)
        _ = try await store.save(draftU)

        let outcomes = try await store.applyRenames([
            idA: idB,
            idB: idC,
            idC: idB,
            idU: idV
        ])

        XCTAssertEqual(outcomes[idA], .destinationAlreadyHasDraft(existing: draftB))
        XCTAssertEqual(outcomes[idB], .destinationAlreadyHasDraft(existing: draftC))
        XCTAssertEqual(outcomes[idC], .destinationAlreadyHasDraft(existing: draftB))
        if case .relocated(let movedU) = outcomes[idU] {
            XCTAssertEqual(movedU.documentID, idV)
            XCTAssertEqual(movedU.editedText, "Draft U")
        } else {
            XCTFail("Expected unrelated valid move u -> v to succeed: \(String(describing: outcomes[idU]))")
        }

        // All three conflicting drafts remain completely intact at their original slots.
        let intactA = await store.loadDraft(for: idA)
        let intactB = await store.loadDraft(for: idB)
        let intactC = await store.loadDraft(for: idC)
        XCTAssertEqual(intactA, draftA)
        XCTAssertEqual(intactB, draftB)
        XCTAssertEqual(intactC, draftC)

        // Duplicate claimants targeting an empty destination plus an upstream dependent move: x -> p, p -> target, q -> target.
        let idX = DocumentID(libraryID: libraryID, relativePath: "dup/x.md")
        let idP = DocumentID(libraryID: libraryID, relativePath: "dup/p.md")
        let idQ = DocumentID(libraryID: libraryID, relativePath: "dup/q.md")
        let idTarget = DocumentID(libraryID: libraryID, relativePath: "dup/target.md")

        let draftX = EditorDraft(documentID: idX, baseRawData: baseRaw, editedText: "Draft X", version: 1)
        let draftP = EditorDraft(documentID: idP, baseRawData: baseRaw, editedText: "Draft P", version: 1)
        let draftQ = EditorDraft(documentID: idQ, baseRawData: baseRaw, editedText: "Draft Q", version: 1)

        _ = try await store.save(draftX)
        _ = try await store.save(draftP)
        _ = try await store.save(draftQ)

        let dupOutcomes = try await store.applyRenames([
            idX: idP,
            idP: idTarget,
            idQ: idTarget
        ])

        XCTAssertEqual(dupOutcomes[idX], .destinationAlreadyHasDraft(existing: draftP))
        XCTAssertEqual(dupOutcomes[idP], .destinationAlreadyHasDraft(existing: draftQ))
        XCTAssertEqual(dupOutcomes[idQ], .destinationAlreadyHasDraft(existing: draftP))

        let intactX = await store.loadDraft(for: idX)
        let intactP = await store.loadDraft(for: idP)
        let intactQ = await store.loadDraft(for: idQ)
        // Unlike loadDraft, loadResult tells an empty reservation from a vacant slot.
        let missingTarget = await store.loadResult(for: idTarget)
        XCTAssertEqual(intactX, draftX)
        XCTAssertEqual(intactP, draftP)
        XCTAssertEqual(intactQ, draftQ)
        XCTAssertEqual(missingTarget, .missing)
    }

    func testApplyRenamesHandlesThreeCycleAndValidSwapWithVersionProgression() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftThreeCycle")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let baseRaw = Data("# Cycle\n\nBody\n".utf8)

        let idA = DocumentID(libraryID: libraryID, relativePath: "cycle/a.md")
        let idB = DocumentID(libraryID: libraryID, relativePath: "cycle/b.md")
        let idC = DocumentID(libraryID: libraryID, relativePath: "cycle/c.md")

        let draftA = EditorDraft(documentID: idA, baseRawData: baseRaw, editedText: "From A", version: 1)
        let draftB = EditorDraft(documentID: idB, baseRawData: baseRaw, editedText: "From B", version: 3)
        let draftC = EditorDraft(documentID: idC, baseRawData: baseRaw, editedText: "From C", version: 2)

        _ = try await store.save(draftA)
        _ = try await store.save(draftB)
        _ = try await store.save(draftC)

        let cycleOutcomes = try await store.applyRenames([
            idA: idB,
            idB: idC,
            idC: idA
        ])

        guard case .relocated(let movedA) = cycleOutcomes[idA],
              case .relocated(let movedB) = cycleOutcomes[idB],
              case .relocated(let movedC) = cycleOutcomes[idC] else {
            return XCTFail("Expected all 3-cycle moves to succeed: \(cycleOutcomes)")
        }

        XCTAssertEqual(movedA.documentID, idB)
        XCTAssertEqual(movedA.relocatedFrom, idA)
        XCTAssertEqual(movedA.editedText, "From A")
        XCTAssertEqual(movedA.version, 4)

        XCTAssertEqual(movedB.documentID, idC)
        XCTAssertEqual(movedB.relocatedFrom, idB)
        XCTAssertEqual(movedB.editedText, "From B")
        XCTAssertEqual(movedB.version, 4)

        XCTAssertEqual(movedC.documentID, idA)
        XCTAssertEqual(movedC.relocatedFrom, idC)
        XCTAssertEqual(movedC.editedText, "From C")
        XCTAssertEqual(movedC.version, 3)

        let loadedB = await store.loadDraft(for: idB)
        let loadedC = await store.loadDraft(for: idC)
        let loadedA = await store.loadDraft(for: idA)
        XCTAssertEqual(loadedB, movedA)
        XCTAssertEqual(loadedC, movedB)
        XCTAssertEqual(loadedA, movedC)

        // Ensure no temporary or backup files remain in Drafts directory.
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.draftsDirectoryURL.path)
        XCTAssertEqual(entries.count, 3)
        XCTAssertTrue(entries.allSatisfy { $0.hasSuffix(".draft.json") && !$0.hasPrefix(".") })
    }

    func testApplyRenamesFailsClosedOnExistingInvalidDestinationWithoutMutation() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftInvalidDestination")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let baseRaw = Data("# Base\n".utf8)

        let idA = DocumentID(libraryID: libraryID, relativePath: "chain/a.md")
        let idB = DocumentID(libraryID: libraryID, relativePath: "chain/b.md")
        let idC = DocumentID(libraryID: libraryID, relativePath: "chain/c.md")
        let idU = DocumentID(libraryID: libraryID, relativePath: "other/u.md")
        let idV = DocumentID(libraryID: libraryID, relativePath: "other/v.md")

        let draftA = EditorDraft(documentID: idA, baseRawData: baseRaw, editedText: "A", version: 1)
        let draftB = EditorDraft(documentID: idB, baseRawData: baseRaw, editedText: "B", version: 1)
        let draftU = EditorDraft(documentID: idU, baseRawData: baseRaw, editedText: "U", version: 1)

        _ = try await store.save(draftA)
        _ = try await store.save(draftB)
        _ = try await store.save(draftU)

        let invalidPayload = Data("{corrupted-draft".utf8)
        let urlC = store.draftFileURL(for: idC)
        try invalidPayload.write(to: urlC, options: .atomic)

        // Existing invalid draft at destination aborts before ANY mutation (even unrelated u -> v).
        do {
            _ = try await store.applyRenames([idA: idB, idB: idC, idU: idV])
            XCTFail("Expected invalidDraft(.corruptedJSON) error")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.corruptedJSON))
        }

        let stillA = await store.loadDraft(for: idA)
        let stillB = await store.loadDraft(for: idB)
        let stillU = await store.loadDraft(for: idU)
        let stillMissingV = await store.loadResult(for: idV)
        XCTAssertEqual(stillA, draftA)
        XCTAssertEqual(stillB, draftB)
        XCTAssertEqual(stillU, draftU)
        XCTAssertEqual(stillMissingV, .missing)
        XCTAssertEqual(try Data(contentsOf: urlC), invalidPayload)

        // Swap where one partner is an existing invalid draft also fails closed without mutating either slot.
        do {
            _ = try await store.applyRenames([idB: idC, idC: idB])
            XCTFail("Expected invalidDraft(.corruptedJSON) error for swap with invalid partner")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.corruptedJSON))
        }
        let stillBAfterSwap = await store.loadDraft(for: idB)
        XCTAssertEqual(stillBAfterSwap, draftB)
        XCTAssertEqual(try Data(contentsOf: urlC), invalidPayload)
    }

    func testApplyRenamesRollsBackStagedCycleOnMidCommitFailureAndHandlesInterruptedWrite() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftCycleRollback")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let baseRaw = Data("# Rollback\n\nOriginal\n".utf8)

        let idA = DocumentID(libraryID: libraryID, relativePath: "rb/a.md")
        let idB = DocumentID(libraryID: libraryID, relativePath: "rb/b.md")
        let idC = DocumentID(libraryID: libraryID, relativePath: "rb/c.md")

        let draftA = EditorDraft(documentID: idA, baseRawData: baseRaw, editedText: "Orig A", version: 1)
        let draftB = EditorDraft(documentID: idB, baseRawData: baseRaw, editedText: "Orig B", version: 2)
        let draftC = EditorDraft(documentID: idC, baseRawData: baseRaw, editedText: "Orig C", version: 3)

        _ = try await store.save(draftA)
        _ = try await store.save(draftB)
        _ = try await store.save(draftC)

        // Let the first cycle rename overwrite its target on disk, then fail the second rename with EIO.
        await store.setCycleRenameOperationForTesting { index, fromPath, toPath in
            if index == 1 {
                return EIO
            }
            return Darwin.rename(fromPath, toPath) == 0 ? 0 : errno
        }

        do {
            _ = try await store.applyRenames([idA: idB, idB: idC, idC: idA])
            XCTFail("Expected persistenceFailed on mid-cycle rename failure")
        } catch let error as EditorDraftStoreError {
            guard case .persistenceFailed(let operation, _) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(operation, "rename staged cycle draft")
        }

        // All three drafts must be rolled back intact with original versions and zero stray temp/backup files.
        let rolledBackA = await store.loadDraft(for: idA)
        let rolledBackB = await store.loadDraft(for: idB)
        let rolledBackC = await store.loadDraft(for: idC)
        XCTAssertEqual(rolledBackA, draftA)
        XCTAssertEqual(rolledBackB, draftB)
        XCTAssertEqual(rolledBackC, draftC)

        let entriesAfterRollback = try FileManager.default.contentsOfDirectory(atPath: store.draftsDirectoryURL.path)
        XCTAssertEqual(entriesAfterRollback.count, 3)
        XCTAssertTrue(entriesAfterRollback.allSatisfy { $0.hasSuffix(".draft.json") && !$0.hasPrefix(".") })

        // High-water marks must not be poisoned by the rolled-back attempt; retrying succeeds cleanly.
        let nextVerB = await store.nextVersion(for: idB)
        XCTAssertEqual(nextVerB, 3)
        await store.setCycleRenameOperationForTesting(nil)
        let retryOutcomes = try await store.applyRenames([idA: idB, idB: idC, idC: idA])
        if case .relocated(let retriedA) = retryOutcomes[idA] {
            XCTAssertEqual(retriedA.documentID, idB)
            XCTAssertEqual(retriedA.editedText, "Orig A")
            XCTAssertEqual(retriedA.version, 3)
        } else {
            XCTFail("Expected retry after rollback to succeed: \(retryOutcomes)")
        }

        // Interrupted partial temp write left behind in Drafts/ is ignored without affecting live drafts.
        let orphanTempURL = store.draftsDirectoryURL.appendingPathComponent(".draft.interrupted.tmp", isDirectory: false)
        try Data("{\"schemaVersion\":1,\"editedText\":\"partial".utf8).write(to: orphanTempURL)
        let listedWithOrphan = await store.listDrafts(forLibraryID: libraryID)
        XCTAssertEqual(listedWithOrphan.count, 3)
        try FileManager.default.removeItem(at: orphanTempURL)

        // Read-only Drafts directory causes save failure without corrupting existing draft or advancing version floor.
        if Darwin.geteuid() != 0 {
            let draftsPath = store.draftsDirectoryURL.path
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsPath)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: draftsPath)

            let beforeFailVersion = await store.nextVersion(for: idA)
            let blockedDraft = EditorDraft(
                documentID: idA,
                baseRawData: baseRaw,
                editedText: "Should fail write",
                version: beforeFailVersion
            )
            do {
                _ = try await store.save(blockedDraft)
                XCTFail("Expected persistenceFailed when drafts directory is read-only")
            } catch let error as EditorDraftStoreError {
                guard case .persistenceFailed = error else {
                    return XCTFail("Unexpected error on read-only drafts directory: \(error)")
                }
            }

            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsPath)
            let versionAfterError = await store.nextVersion(for: idA)
            XCTAssertEqual(versionAfterError, beforeFailVersion)
            let retrySave = try await store.save(blockedDraft)
            XCTAssertEqual(retrySave, .saved(blockedDraft))
        }
    }

    // MARK: - 7. Large-File Hot Path I/O Reduction & Multi-Instance Correctness

    func testTwoMiBHotPathAvoidsRepeatedDiskReadsAndCrossLibraryRenameDiscovery() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftTwoMiBHotPath")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libA = UUID()
        let libB = UUID()
        let libC = UUID()
        let libEmpty = UUID()

        let line = "# Section heading with repeated markdown prose for 2 MiB draft test.\n"
        let repeatCount = (2 * 1024 * 1024) / line.utf8.count + 1
        let twoMiBText = String(repeating: line, count: repeatCount)
        let twoMiBRaw = Data(twoMiBText.utf8)
        XCTAssertGreaterThanOrEqual(twoMiBRaw.count, 2 * 1024 * 1024)
        let twoMiBSHA = DocumentRevisionHasher.sha256Hex(data: twoMiBRaw)
        let profile = SourceEncodingProfile.defaultUTF8LF

        let docA = DocumentID(libraryID: libA, relativePath: "large.md")
        let docB = DocumentID(libraryID: libB, relativePath: "other-lib-b.md")
        let docC = DocumentID(libraryID: libC, relativePath: "other-lib-c.md")

        let fsA = FilesystemIdentity(systemNumber: 7, fileNumber: 1_001)
        let fsB = FilesystemIdentity(systemNumber: 7, fileNumber: 2_002)
        let fsC = FilesystemIdentity(systemNumber: 7, fileNumber: 3_003)

        _ = try await store.save(
            EditorDraft(
                documentID: docB,
                baseRawData: Data("# Lib B\n".utf8),
                editedText: "# Lib B edited\n",
                version: 1,
                baseFilesystemIdentity: fsB
            )
        )
        _ = try await store.save(
            EditorDraft(
                documentID: docC,
                baseRawData: Data("# Lib C\n".utf8),
                editedText: "# Lib C edited\n",
                version: 1,
                baseFilesystemIdentity: fsC
            )
        )

        // Consecutive saves and nextVersion on a 2 MiB file should not re-read/re-decode the on-disk file.
        await store.resetStorageMetricsForTesting()
        let v1 = EditorDraft(
            documentID: docA,
            baseRawData: twoMiBRaw,
            baseRevision: twoMiBSHA,
            encodingProfile: profile,
            editedText: twoMiBText + "\nEdit 1\n",
            version: 1,
            baseFilesystemIdentity: fsA
        )
        let v2 = EditorDraft(
            documentID: docA,
            baseRawData: twoMiBRaw,
            baseRevision: twoMiBSHA,
            encodingProfile: profile,
            editedText: twoMiBText + "\nEdit 2\n",
            version: 2,
            baseFilesystemIdentity: fsA
        )
        let v3 = EditorDraft(
            documentID: docA,
            baseRawData: twoMiBRaw,
            baseRevision: twoMiBSHA,
            encodingProfile: profile,
            editedText: twoMiBText + "\nEdit 3\n",
            version: 3,
            baseFilesystemIdentity: fsA
        )

        let save1 = try await store.save(v1)
        let save2 = try await store.save(v2)
        let save3 = try await store.save(v3)
        let nextAfterSaves = await store.nextVersion(for: docA)
        XCTAssertEqual(save1, .saved(v1))
        XCTAssertEqual(save2, .saved(v2))
        XCTAssertEqual(save3, .saved(v3))
        XCTAssertEqual(nextAfterSaves, 4)

        let warmMetrics = await store.storageMetrics
        XCTAssertEqual(warmMetrics.draftFileReads, 0)
        XCTAssertEqual(warmMetrics.draftJSONDecodes, 0)
        XCTAssertEqual(warmMetrics.baseSHA256Hashes, 1)
        XCTAssertEqual(warmMetrics.baseUTF8Validations, 1)
        XCTAssertGreaterThanOrEqual(warmMetrics.directoryFsyncs, 3)

        // Cold store: ordinary open in an unrelated library must decode ZERO drafts from libA/libB/libC.
        let coldStore = EditorDraftStore(stateURL: stateURL)
        let emptyLibDoc = DocumentID(libraryID: libEmpty, relativePath: "readme.md")
        let emptyOutcome = await coldStore.restoreOutcome(
            for: emptyLibDoc,
            currentDiskRevision: twoMiBSHA,
            currentFilesystemIdentity: FilesystemIdentity(systemNumber: 7, fileNumber: 9_999)
        )
        XCTAssertEqual(emptyOutcome, .none)
        let afterEmptyOpenMetrics = await coldStore.storageMetrics
        XCTAssertEqual(afterEmptyOpenMetrics.draftFileReads, 0)
        XCTAssertEqual(afterEmptyOpenMetrics.draftJSONDecodes, 0)

        // Cold store: ordinary opens in libA scan libA's draft once (skipping libB/libC), then hit stat cache.
        let unrelatedA1 = DocumentID(libraryID: libA, relativePath: "ordinary-1.md")
        let unrelatedA2 = DocumentID(libraryID: libA, relativePath: "ordinary-2.md")
        let openA1 = await coldStore.restoreOutcome(
            for: unrelatedA1,
            currentDiskRevision: twoMiBSHA,
            currentFilesystemIdentity: FilesystemIdentity(systemNumber: 7, fileNumber: 8_001)
        )
        XCTAssertEqual(openA1, .none)
        let afterFirstLibAOpen = await coldStore.storageMetrics
        XCTAssertEqual(afterFirstLibAOpen.draftFileReads, 1)
        XCTAssertEqual(afterFirstLibAOpen.draftJSONDecodes, 1)
        XCTAssertEqual(afterFirstLibAOpen.baseSHA256Hashes, 1)

        let openA2 = await coldStore.restoreOutcome(
            for: unrelatedA2,
            currentDiskRevision: twoMiBSHA,
            currentFilesystemIdentity: FilesystemIdentity(systemNumber: 7, fileNumber: 8_002)
        )
        XCTAssertEqual(openA2, .none)
        let afterSecondLibAOpen = await coldStore.storageMetrics
        XCTAssertEqual(afterSecondLibAOpen.draftFileReads, 1)
        XCTAssertEqual(afterSecondLibAOpen.draftJSONDecodes, 1)

        // Rename discovery by FilesystemIdentity still finds libA's 2 MiB draft accurately.
        let renamedDocA = DocumentID(libraryID: libA, relativePath: "large-renamed.md")
        let renamedOutcome = await coldStore.restoreOutcome(
            for: renamedDocA,
            currentDiskRevision: twoMiBSHA,
            currentFilesystemIdentity: fsA
        )
        XCTAssertEqual(renamedOutcome, .foundRenamed(draft: v3, from: docA, diskRelation: .matchesBase))

        // Subsequent nextVersion, save(v4), and version-guarded discard reuse stat cache with zero extra reads.
        await coldStore.resetStorageMetricsForTesting()
        let coldNext = await coldStore.nextVersion(for: docA)
        XCTAssertEqual(coldNext, 4)
        let v4 = EditorDraft(
            documentID: docA,
            baseRawData: twoMiBRaw,
            baseRevision: twoMiBSHA,
            encodingProfile: profile,
            editedText: twoMiBText + "\nEdit 4\n",
            version: 4,
            baseFilesystemIdentity: fsA
        )
        let save4 = try await coldStore.save(v4)
        XCTAssertEqual(save4, .saved(v4))
        let discard4 = try await coldStore.discard(for: docA, upToVersion: 4)
        XCTAssertEqual(discard4, .discarded(previousVersion: 4))

        let postSaveDiscardMetrics = await coldStore.storageMetrics
        XCTAssertEqual(postSaveDiscardMetrics.draftFileReads, 0)
        XCTAssertEqual(postSaveDiscardMetrics.draftJSONDecodes, 0)
        XCTAssertEqual(postSaveDiscardMetrics.baseSHA256Hashes, 1)
    }

    func testMultipleStoreInstancesRespectDurableMonotonicVersions() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftMultiInstance")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store1 = EditorDraftStore(stateURL: stateURL)
        let store2 = EditorDraftStore(stateURL: stateURL)

        let docID = DocumentID(libraryID: UUID(), relativePath: "shared.md")
        let baseRaw = Data("# Shared\n\nBase\n".utf8)

        let v1 = EditorDraft(documentID: docID, baseRawData: baseRaw, editedText: "V1", version: 1)
        let v2 = EditorDraft(documentID: docID, baseRawData: baseRaw, editedText: "V2", version: 2)
        let v3 = EditorDraft(documentID: docID, baseRawData: baseRaw, editedText: "V3", version: 3)

        let s1Save1 = try await store1.save(v1)
        XCTAssertEqual(s1Save1, .saved(v1))

        // Second instance advances the durable version on disk to v2.
        let s2Save2 = try await store2.save(v2)
        XCTAssertEqual(s2Save2, .saved(v2))

        // First instance must detect the external disk replacement via stat invalidation and reject stale ops.
        let s1StaleV2 = try await store1.save(v2)
        XCTAssertEqual(s1StaleV2, .ignoredStale(currentVersion: 2))
        let s1Next = await store1.nextVersion(for: docID)
        XCTAssertEqual(s1Next, 3)
        let s1StaleDiscard = try await store1.discard(for: docID, upToVersion: 1)
        XCTAssertEqual(s1StaleDiscard, .ignoredStale(currentVersion: 2))

        // First instance saves v3; second instance then rejects stale v3 and sees v3 on disk.
        let s1Save3 = try await store1.save(v3)
        XCTAssertEqual(s1Save3, .saved(v3))
        let s2StaleV3 = try await store2.save(v3)
        XCTAssertEqual(s2StaleV3, .ignoredStale(currentVersion: 3))
        let loadedByStore2 = await store2.loadDraft(for: docID)
        XCTAssertEqual(loadedByStore2, v3)
    }

    // MARK: - 8. Deterministic Crash Recovery During Cycle Commits (F15)

    func testCycleCommitCrashAtEveryStageRecoversDeterministicallyOnRestart() async throws {
        // Test crash right after journal commit (0 renames), mid-swap (1 of 2 renames),
        // and after all renames completed before journal unlink (2 of 2 renames).
        for crashAfterRenames in [0, 1, 2] {
            let workspace = try makeTempDirectory(prefix: "DraftCycleCrash-\(crashAfterRenames)")
            defer { try? FileManager.default.removeItem(at: workspace) }

            let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
            let preCrashStore = EditorDraftStore(stateURL: stateURL)

            let libraryID = try XCTUnwrap(BetaSlot.libraryID)
            let baseRaw = Data("# Swap\n\nOriginal\n".utf8)
            let idA = DocumentID(libraryID: libraryID, relativePath: BetaSlot.swapPath)
            let idB = DocumentID(libraryID: libraryID, relativePath: "swap/b.md")
            let draftA = EditorDraft(documentID: idA, baseRawData: baseRaw, editedText: "Draft A edits", version: 2)
            let draftB = EditorDraft(documentID: idB, baseRawData: baseRaw, editedText: "Draft B edits", version: 3)

            _ = try await preCrashStore.save(draftA)
            _ = try await preCrashStore.save(draftB)

            await preCrashStore.setCycleCrashAfterRenamesForTesting(crashAfterRenames)
            do {
                _ = try await preCrashStore.applyRenames([idA: idB, idB: idA])
                XCTFail("Expected simulated crash after \(crashAfterRenames) renames")
            } catch let error as EditorDraftStoreError {
                guard case .persistenceFailed(let operation, _) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(operation, "simulated cycle commit crash")
            }

            // Confirm durable cycle journal is present on disk before restart.
            let preRestartEntries = try FileManager.default.contentsOfDirectory(
                atPath: preCrashStore.draftsDirectoryURL.path
            )
            XCTAssertTrue(
                preRestartEntries.contains(where: { EditorDraftStore.isSafeCycleJournalFileName($0) }),
                "Expected durable cycle journal on disk after simulated crash (\(crashAfterRenames))"
            )

            // Simulate a beta crash with the original byte-keyed slot and manifest.
            let journalURL = preCrashStore.draftsDirectoryURL.appendingPathComponent(
                try XCTUnwrap(preRestartEntries.first(where: EditorDraftStore.isSafeCycleJournalFileName))
            )
            let betaName = BetaSlot.swapName
            let betaURL = preCrashStore.draftsDirectoryURL.appendingPathComponent(betaName)
            try FileManager.default.moveItem(at: preCrashStore.draftFileURL(for: idA), to: betaURL)
            let manifest = try String(contentsOf: journalURL, encoding: .utf8)
            try manifest.replacingOccurrences(of: EditorDraftStore.draftFileName(for: idA), with: betaName)
                .write(to: journalURL, atomically: true, encoding: .utf8)

            // With only journal, backups and stages, the root check must still find the library
            // without replaying the transaction or decoding draft bodies.
            let restartedStore = EditorDraftStore(stateURL: stateURL)
            if crashAfterRenames == 0 {
                try FileManager.default.removeItem(at: betaURL)
                try FileManager.default.removeItem(at: preCrashStore.draftFileURL(for: idB))
                XCTAssertFalse(try restartedStore.hasRecords(forLibraryID: UUID()))
            }
            XCTAssertTrue(try restartedStore.hasRecords(forLibraryID: libraryID))
            let metrics = await restartedStore.storageMetrics
            XCTAssertEqual(metrics.draftFileReads, 0)
            XCTAssertEqual(metrics.draftJSONDecodes, 0)

            // Restart recovery runs deterministically on first access and preserves BOTH drafts with zero data loss.
            let recoveredAtA = await restartedStore.loadDraft(for: idA)
            let recoveredAtB = await restartedStore.loadDraft(for: idB)
            XCTAssertEqual(recoveredAtB?.documentID, idB)
            XCTAssertEqual(recoveredAtB?.editedText, "Draft A edits")
            XCTAssertEqual(recoveredAtB?.relocatedFrom, idA)
            XCTAssertEqual(recoveredAtB?.version, 4)

            XCTAssertEqual(recoveredAtA?.documentID, idA)
            XCTAssertEqual(recoveredAtA?.editedText, "Draft B edits")
            XCTAssertEqual(recoveredAtA?.relocatedFrom, idB)
            XCTAssertEqual(recoveredAtA?.version, 4)

            // All journal, staged temp, and backup files must be cleaned up after recovery.
            let postRestartEntries = try FileManager.default.contentsOfDirectory(
                atPath: restartedStore.draftsDirectoryURL.path
            )
            XCTAssertEqual(postRestartEntries.count, 2)
            XCTAssertTrue(postRestartEntries.allSatisfy { $0.hasSuffix(".draft.json") && !$0.hasPrefix(".") })
        }
    }

    func testCycleCommitCrashFallsBackToBackupRollbackWhenRemainingStagedTempIsMissing() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftCycleCrashFallbackRollback")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let preCrashStore = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let baseRaw = Data("# Fallback\n\nBody\n".utf8)
        let idA = DocumentID(libraryID: libraryID, relativePath: "fb/a.md")
        let idB = DocumentID(libraryID: libraryID, relativePath: "fb/b.md")
        let draftA = EditorDraft(documentID: idA, baseRawData: baseRaw, editedText: "Original A", version: 1)
        let draftB = EditorDraft(documentID: idB, baseRawData: baseRaw, editedText: "Original B", version: 2)

        _ = try await preCrashStore.save(draftA)
        _ = try await preCrashStore.save(draftB)

        // Crash right after rename 0 has overwritten slot B with relocated A, leaving slot A untouched.
        await preCrashStore.setCycleCrashAfterRenamesForTesting(1)
        do {
            _ = try await preCrashStore.applyRenames([idA: idB, idB: idA])
            XCTFail("Expected simulated crash")
        } catch is EditorDraftStoreError {
            // Expected.
        }

        // Remove the remaining staged temp file so roll-forward cannot proceed; recovery must roll back from backups.
        let entries = try FileManager.default.contentsOfDirectory(atPath: preCrashStore.draftsDirectoryURL.path)
        let remainingStages = entries.filter { $0.hasPrefix(".draft.stage.") }
        XCTAssertEqual(remainingStages.count, 1)
        for stageName in remainingStages {
            try FileManager.default.removeItem(
                at: preCrashStore.draftsDirectoryURL.appendingPathComponent(stageName, isDirectory: false)
            )
        }

        let restartedStore = EditorDraftStore(stateURL: stateURL)
        let restoredA = await restartedStore.loadDraft(for: idA)
        let restoredB = await restartedStore.loadDraft(for: idB)
        XCTAssertEqual(restoredA, draftA)
        XCTAssertEqual(restoredB, draftB)

        let postEntries = try FileManager.default.contentsOfDirectory(atPath: restartedStore.draftsDirectoryURL.path)
        XCTAssertEqual(postEntries.count, 2)
        XCTAssertTrue(postEntries.allSatisfy { $0.hasSuffix(".draft.json") && !$0.hasPrefix(".") })
    }

    func testOmittedDisjointCyclePreservesRecoveryFiles() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let state = workspace.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let library = UUID()
        let ids = ["a.md", "b.md", "c.md", "d.md"].map { DocumentID(libraryID: library, relativePath: $0) }
        for id in ids { try await store.save(EditorDraft(documentID: id, baseRawData: Data(), editedText: id.relativePath)) }
        await store.setCycleCrashAfterRenamesForTesting(3)
        do {
            try await store.applyRenames([ids[0]: ids[1], ids[1]: ids[0], ids[2]: ids[3], ids[3]: ids[2]])
            XCTFail("Expected interrupted commit")
        } catch is EditorDraftStoreError {}

        let directory = store.draftsDirectoryURL
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let url = try XCTUnwrap(files.first { EditorDraftStore.isSafeCycleJournalFileName($0.lastPathComponent) })
        let original = try Data(contentsOf: url)
        let journal = try JSONDecoder().decode(EditorDraftStore.CycleRenameJournal.self, from: original)
        XCTAssertEqual(journal.entries.count, 4)
        let partial = EditorDraftStore.CycleRenameJournal(schemaVersion: journal.schemaVersion, journalID: journal.journalID,
                                                          entries: Array(journal.entries.prefix(2)))
        try JSONEncoder().encode(partial).write(to: url)
        let restarted = EditorDraftStore(stateURL: state)
        XCTAssertThrowsError(try restarted.hasRecords(forLibraryID: UUID()))
        let swept = try await restarted.sweepStaleTemporaryFiles(olderThan: 0)
        XCTAssertEqual(swept, 0)
        for file in files { XCTAssertTrue(FileManager.default.fileExists(atPath: file.path)) }
        try original.write(to: url)
        let recovered = await restarted.loadDraft(for: ids[2])
        XCTAssertEqual(recovered?.editedText, "d.md")
    }

    func testSweepPreservesUnjournaledCycleArtifacts() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = EditorDraftStore(stateURL: workspace.appendingPathComponent("state.json"))
        let directory = store.draftsDirectoryURL
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let transaction = UUID().uuidString.lowercased()
        for kind in ["backup", "stage"] {
            let url = directory.appendingPathComponent(".draft.\(kind).\(transaction).0.tmp")
            try Data("recoverable".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path)
        }
        let swept = try await store.sweepStaleTemporaryFiles(olderThan: 0)
        XCTAssertEqual(swept, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)
    }

    func testRewrittenCommitCannotSeedClonePrefix() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = EditorDraftStore(stateURL: workspace.appendingPathComponent("state.json"))
        let library = UUID()
        let a = DocumentID(libraryID: library, relativePath: "a.md")
        let b = DocumentID(libraryID: library, relativePath: "b.md")
        let base = Data(repeating: 65, count: 65537)
        for id in [a, b] { try await store.save(EditorDraft(documentID: id, baseRawData: base, editedText: id.relativePath)) }
        await store.setCycleRenameOperationForTesting { index, from, to in
            guard Darwin.rename(from, to) == 0 else { return errno }
            do {
                let url = URL(fileURLWithPath: to)
                // Move the base field to the end without changing the JSON length or values.
                let data = try Data(contentsOf: url)
                guard let comma = data.firstIndex(of: 0x2C) else { return EIO }
                var reordered = Data([0x7B])
                reordered.append(data[(comma + 1)...].dropLast())
                reordered.append(0x2C)
                reordered.append(data[1..<comma])
                reordered.append(0x7D)
                try reordered.write(to: url, options: index == 0 ? .atomic : [])
                return 0
            } catch { return EIO }
        }
        try await store.applyRenames([a: b, b: a])
        for id in [a, b] {
            let cached = await store.metadataCacheByFileName[EditorDraftStore.draftFileName(for: id)]
            XCTAssertNil(cached)
            let draft = EditorDraft(documentID: id, baseRawData: base, editedText: "next", version: 10)
            try await store.save(draft)
            XCTAssertEqual(try JSONDecoder().decode(EditorDraft.self, from: Data(contentsOf: store.draftFileURL(for: id))), draft)
        }
    }

    func testInterruptedRollbackPreservesBackupsUntilJournalCanBeVerified() async throws {
        let workspace = try makeTempDirectory(prefix: "InterruptedRollback")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let state = workspace.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let library = UUID()
        let ids = ["a.md", "b.md", "c.md"].map { DocumentID(libraryID: library, relativePath: $0) }
        let originals = ids.map { EditorDraft(documentID: $0, baseRawData: Data(), editedText: $0.relativePath) }
        for draft in originals { try await store.save(draft) }
        await store.setCycleCrashAfterRenamesForTesting(2)
        do {
            try await store.applyRenames([ids[0]: ids[1], ids[1]: ids[2], ids[2]: ids[0]])
            XCTFail("Expected interrupted commit")
        } catch is EditorDraftStoreError {}

        let directory = store.draftsDirectoryURL
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let journalURL = try XCTUnwrap(files.first { EditorDraftStore.isSafeCycleJournalFileName($0.lastPathComponent) })
        let journalData = try Data(contentsOf: journalURL)
        let journal = try JSONDecoder().decode(EditorDraftStore.CycleRenameJournal.self, from: journalData)
        // A rollback consumed the first backup before the second restoration could run.
        let first = try XCTUnwrap(journal.entries.first)
        try FileManager.default.removeItem(at: directory.appendingPathComponent(first.targetFileName))
        try FileManager.default.moveItem(at: directory.appendingPathComponent(first.backupFileName),
                                         to: directory.appendingPathComponent(first.targetFileName))
        let backup = directory.appendingPathComponent(journal.entries[1].backupFileName)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: backup.path)
        try Data("broken".utf8).write(to: journalURL)
        let restarted = EditorDraftStore(stateURL: state)
        XCTAssertThrowsError(try restarted.hasRecords(forLibraryID: UUID()))
        _ = await restarted.listDrafts()
        let swept = try await restarted.sweepStaleTemporaryFiles(olderThan: 0)
        XCTAssertEqual(swept, 0)
        do {
            try await restarted.purgeLibrary(library)
            XCTFail("Purge must wait for recovery")
        } catch is EditorDraftStoreError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        try journalData.write(to: journalURL)
        for original in originals {
            let restored = await restarted.loadDraft(for: original.documentID)
            XCTAssertEqual(restored, original)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, originals.count)
    }

    func testLargeAutosaveKeepsStandaloneJSONWhenBaseOrSlotChanges() async throws {
        let workspace = try makeTempDirectory(prefix: "StandaloneAutosave")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = EditorDraftStore(stateURL: workspace.appendingPathComponent("state.json"))
        let id = DocumentID(libraryID: UUID(), relativePath: "large.md")
        let slot = store.draftFileURL(for: id)
        for version in 1...5 {
            let base = Data(repeating: version < 4 ? 65 : 66, count: 65_537)
            let draft = EditorDraft(documentID: id, baseRawData: base,
                                    editedText: version == 1 ? String(repeating: "long", count: 20_000) : "短 \(version)",
                                    version: UInt64(version))
            if version == 3 {
                // An external writer may have replaced our file with differently ordered v1 JSON.
                let previous = try JSONDecoder().decode(EditorDraft.self, from: Data(contentsOf: slot))
                try JSONEncoder().encode(previous).write(to: slot, options: .atomic)
            }
            try await store.save(draft)
            XCTAssertEqual(try JSONDecoder().decode(EditorDraft.self, from: Data(contentsOf: slot)), draft)
        }
    }

    func testStaleTemporaryFileSweepRemovesOnlyOldOwnedTempFiles() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftStaleTempSweep")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "live.md")
        let liveDraft = EditorDraft(
            documentID: docID,
            baseRawData: Data("# Live\n".utf8),
            editedText: "# Live edited\n",
            version: 1
        )
        _ = try await store.save(liveDraft)

        let draftsDir = store.draftsDirectoryURL
        let staleTempURL = draftsDir.appendingPathComponent(".draft.\(UUID().uuidString).tmp", isDirectory: false)
        let freshTempURL = draftsDir.appendingPathComponent(".draft.\(UUID().uuidString).tmp", isDirectory: false)
        let userFileURL = draftsDir.appendingPathComponent("user-keep.txt", isDirectory: false)
        let outsideTarget = workspace.appendingPathComponent("outside.txt", isDirectory: false)
        let symlinkTempURL = draftsDir.appendingPathComponent(".draft.symlink.tmp", isDirectory: false)

        try Data("stale".utf8).write(to: staleTempURL)
        try Data("fresh".utf8).write(to: freshTempURL)
        try Data("keep".utf8).write(to: userFileURL)
        try Data("victim".utf8).write(to: outsideTarget)
        try FileManager.default.createSymbolicLink(at: symlinkTempURL, withDestinationURL: outsideTarget)

        let oldDate = Date(timeIntervalSinceNow: -7_200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleTempURL.path)

        // Fresh cold store automatically sweeps old (> 1h) owned temp files on startup without touching fresh/symlink/live files.
        let restartedStore = EditorDraftStore(stateURL: stateURL)
        let loaded = await restartedStore.loadDraft(for: docID)
        XCTAssertEqual(loaded, liveDraft)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleTempURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshTempURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: userFileURL.path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: symlinkTempURL.path), outsideTarget.path)
        XCTAssertEqual(try Data(contentsOf: outsideTarget), Data("victim".utf8))

        // Explicit sweep with minimumAge 0 cleans the remaining fresh regular temp file, still sparing symlinks & user files.
        let explicitSwept = try await restartedStore.sweepStaleTemporaryFiles(olderThan: 0)
        XCTAssertEqual(explicitSwept, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshTempURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: userFileURL.path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: symlinkTempURL.path), outsideTarget.path)
        XCTAssertEqual(try Data(contentsOf: outsideTarget), Data("victim".utf8))
    }

    // MARK: - 9. Bounded Validated-Base Memoization & Corruption Protection (F45)

    func testValidatedBaseMemoizationSkipsRehashOnAutosaveButCatchesTamperedBytesAndRespectsBounds() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftBaseMemoization")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "memo.md")
        let baseRaw = Data(String(repeating: "Memoized base line.\n", count: 2_000).utf8)
        let baseSHA = DocumentRevisionHasher.sha256Hex(data: baseRaw)
        let profile = try XCTUnwrap(SourceTextCodec.decode(baseRaw)).profile

        await store.resetStorageMetricsForTesting()

        // First save hashes & UTF-8-validates once.
        _ = try await store.save(
            EditorDraft(
                documentID: docID,
                baseRawData: baseRaw,
                baseRevision: baseSHA,
                encodingProfile: profile,
                editedText: "Edit 1",
                version: 1
            )
        )
        // Second save with shared Data buffer hits O(1) backing-bytes fast path.
        _ = try await store.save(
            EditorDraft(
                documentID: docID,
                baseRawData: baseRaw,
                baseRevision: baseSHA,
                encodingProfile: profile,
                editedText: "Edit 2",
                version: 2
            )
        )
        // Third save with distinct copied Data of identical bytes also skips re-hash & UTF-8 decode.
        let copiedBaseRaw = Data(Array(baseRaw))
        _ = try await store.save(
            EditorDraft(
                documentID: docID,
                baseRawData: copiedBaseRaw,
                baseRevision: baseSHA,
                encodingProfile: profile,
                editedText: "Edit 3",
                version: 3
            )
        )

        let metrics = await store.storageMetrics
        XCTAssertEqual(metrics.baseSHA256Hashes, 1)
        XCTAssertEqual(metrics.baseUTF8Validations, 1)
        XCTAssertGreaterThanOrEqual(metrics.directoryFsyncs, 3)

        // Tampered bytes with the SAME baseRevision and SAME byte count must NEVER bypass validation.
        var tamperedBytes = Array(baseRaw)
        tamperedBytes[0] ^= 0xFF
        let tamperedDraft = EditorDraft(
            documentID: docID,
            baseRawData: Data(tamperedBytes),
            baseRevision: baseSHA,
            encodingProfile: profile,
            editedText: "Tampered",
            version: 4
        )
        do {
            _ = try await store.save(tamperedDraft)
            XCTFail("Expected tampered base bytes to fail validation despite matching revision & count")
        } catch let error as EditorDraftStoreError {
            XCTAssertEqual(error, .invalidDraft(.baseRevisionMismatch))
        }

        // Load path ALWAYS performs full SHA-256 & UTF-8 verification even when the save cache is warm.
        await store.resetStorageMetricsForTesting()
        let loaded = await store.loadResult(for: docID)
        guard case .loaded = loaded else {
            return XCTFail("Expected .loaded, got \(loaded)")
        }
        let loadMetrics = await store.storageMetrics
        XCTAssertEqual(loadMetrics.baseSHA256Hashes, 1)
        XCTAssertEqual(loadMetrics.baseUTF8Validations, 1)

        // Discarding a document evicts its cached base entry.
        _ = try await store.discard(for: docID)
        let cachedAfterDiscard = await store.validatedBaseCacheCountForTesting()
        XCTAssertEqual(cachedAfterDiscard, 0)

        // The cache fills to defaultMaxValidatedBaseEntries, then drops only the least recently used document.
        func save(_ index: Int, version: UInt64) async throws -> Int {
            await store.resetStorageMetricsForTesting()
            _ = try await store.save(
                EditorDraft(
                    documentID: DocumentID(libraryID: libraryID, relativePath: "bounded-\(index).md"),
                    baseRawData: Data("Document \(index)\n".utf8),
                    editedText: "Edited \(index)",
                    version: version
                )
            )
            return await store.storageMetrics.baseSHA256Hashes
        }
        let limit = EditorDraftStore.defaultMaxValidatedBaseEntries
        for index in 0..<limit { _ = try await save(index, version: 1) }
        let filledCount = await store.validatedBaseCacheCountForTesting()
        XCTAssertEqual(filledCount, limit)
        let touched = try await save(0, version: 2)
        XCTAssertEqual(touched, 0)
        let added = try await save(limit, version: 1)
        XCTAssertEqual(added, 1)
        let retained = try await save(0, version: 3)
        XCTAssertEqual(retained, 0, "Recently used bases stay cached")
        let evicted = try await save(1, version: 2)
        XCTAssertEqual(evicted, 1, "The least recently used base is checked again")
        let cachedCount = await store.validatedBaseCacheCountForTesting()
        XCTAssertEqual(cachedCount, limit)

        let purgedCount = try await store.purgeLibrary(libraryID)
        XCTAssertGreaterThan(purgedCount, 0)
        let cachedAfterPurge = await store.validatedBaseCacheCountForTesting()
        let cachedBytesAfterPurge = await store.validatedBaseCacheTotalBytesForTesting()
        XCTAssertEqual(cachedAfterPurge, 0)
        XCTAssertEqual(cachedBytesAfterPurge, 0)
    }

    func testValidatedBaseCacheStaysWithinItsByteLimit() async throws {
        let workspace = try makeAutoCleaningTempDirectory(prefix: "DraftBaseByteLimit")
        let store = EditorDraftStore(stateURL: workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false))
        let libraryID = UUID()
        let baseBytes = 6 * 1024 * 1024
        XCTAssertGreaterThan(baseBytes * 3, EditorDraftStore.defaultMaxValidatedBaseTotalBytes)
        for (index, byte) in [UInt8]([0x61, 0x62, 0x63]).enumerated() {
            _ = try await store.save(
                EditorDraft(
                    documentID: DocumentID(libraryID: libraryID, relativePath: "large-\(index).md"),
                    baseRawData: Data(repeating: byte, count: baseBytes),
                    editedText: "Edited",
                    version: 1
                )
            )
        }
        let count = await store.validatedBaseCacheCountForTesting()
        let bytes = await store.validatedBaseCacheTotalBytesForTesting()
        XCTAssertEqual(count, 2)
        XCTAssertEqual(bytes, baseBytes * 2)
    }

    // MARK: - 10. Safe Per-Library Draft Presence Probe

    func testSafePerLibraryDraftPresenceProbeHandlesMissingPresentSymlinksAndZeroBodyReads() async throws {
        let workspace = try makeTempDirectory(prefix: "DraftPresenceProbe")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        let store = EditorDraftStore(stateURL: stateURL)

        let libA = UUID()
        let libB = UUID()

        // Missing Drafts directory reports no records without creating it.
        XCTAssertFalse(try store.hasRecords(forLibraryID: libA))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.draftsDirectoryURL.path))

        // Save a draft in libA; probe finds only libA with 0 file reads.
        let docA = DocumentID(libraryID: libA, relativePath: "notes.md")
        _ = try await store.save(
            EditorDraft(
                documentID: docA,
                baseRawData: Data("# Lib A\n".utf8),
                editedText: "# Lib A edited\n",
                version: 1
            )
        )
        let coldStore = EditorDraftStore(stateURL: stateURL)
        XCTAssertTrue(try coldStore.hasRecords(forLibraryID: libA))
        XCTAssertFalse(try coldStore.hasRecords(forLibraryID: libB))
        let probeMetrics = await coldStore.storageMetrics
        XCTAssertEqual(probeMetrics.draftFileReads, 0)
        XCTAssertEqual(probeMetrics.draftJSONDecodes, 0)

        // Symlinked canonical slot for libB fails closed while libA remains unaffected.
        let outsideFile = workspace.appendingPathComponent("external.md", isDirectory: false)
        try Data("secret".utf8).write(to: outsideFile)
        let libBSymlinkSlot = store.draftFileURL(for: DocumentID(libraryID: libB, relativePath: "evil.md"))
        try FileManager.default.createSymbolicLink(at: libBSymlinkSlot, withDestinationURL: outsideFile)

        XCTAssertThrowsError(try coldStore.hasRecords(forLibraryID: libB))
        XCTAssertTrue(try coldStore.hasRecords(forLibraryID: libA))

        // Symlinked Drafts directory fails closed.
        let symlinkWorkspace = try makeTempDirectory(prefix: "DraftPresenceSymlinkDir")
        defer { try? FileManager.default.removeItem(at: symlinkWorkspace) }
        let symlinkStateURL = symlinkWorkspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)
        try FileManager.default.createDirectory(
            at: symlinkStateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let symlinkStore = EditorDraftStore(stateURL: symlinkStateURL)
        let externalDir = symlinkWorkspace.appendingPathComponent("ExternalDir", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkStore.draftsDirectoryURL, withDestinationURL: externalDir)
        XCTAssertThrowsError(try symlinkStore.hasRecords(forLibraryID: libA))
        let blocked = await symlinkStore.loadResult(for: docA)
        guard case .invalid(.unreadableFile) = blocked else {
            return XCTFail("A blocked directory must not be classified as a nonregular draft slot")
        }
    }
}
