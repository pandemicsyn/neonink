import CryptoKit
import Foundation
import NeonInkCore
import XCTest

final class LibraryReconciliationTests: XCTestCase {
    private func makeTempDirectory(prefix: String = "NeonInkChangesUnit") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeBytes(_ data: Data, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeMetadata(
        libraryID: UUID,
        path: String,
        content: String,
        identity: FilesystemIdentity? = nil
    ) -> DocumentRevisionMetadata {
        let data = Data(content.utf8)
        return DocumentRevisionMetadata(
            documentID: DocumentID(libraryID: libraryID, relativePath: path),
            revision: DocumentRevisionHasher.sha256Hex(data: data),
            filesystemIdentity: identity,
            fileSize: Int64(data.count),
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    // MARK: - Streaming SHA-256 Hasher

    func testStreamingSHA256MatchesCryptoKitAcrossEmptySmallAndMultiChunkFiles() throws {
        let root = try makeTempDirectory(prefix: "Hasher")
        defer { try? FileManager.default.removeItem(at: root) }

        let emptyURL = try writeBytes(Data(), to: "empty.md", in: root)
        let smallData = Data("# Neon Ink\n\nStable revision hashing.\n".utf8)
        let smallURL = try writeBytes(smallData, to: "small.md", in: root)

        // ~20 KiB payload hashed with a 1 KiB chunk size to exercise multi-chunk streaming.
        let largeData = Data((0..<20_480).map { UInt8($0 % 251) })
        let largeURL = try writeBytes(largeData, to: "large.md", in: root)

        let expectedEmpty = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        let expectedSmall = SHA256.hash(data: smallData).map { String(format: "%02x", $0) }.joined()
        let expectedLarge = SHA256.hash(data: largeData).map { String(format: "%02x", $0) }.joined()

        XCTAssertEqual(DocumentRevisionHasher.emptyContentRevision, expectedEmpty)
        XCTAssertEqual(try DocumentRevisionHasher.sha256Hex(ofFileAt: emptyURL), expectedEmpty)
        XCTAssertEqual(try DocumentRevisionHasher.sha256Hex(ofFileAt: smallURL), expectedSmall)
        XCTAssertEqual(try DocumentRevisionHasher.sha256Hex(ofFileAt: largeURL, chunkSize: 1024), expectedLarge)
        XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: largeData), expectedLarge)
    }

    func testStreamingSHA256RespectsTaskCancellation() async throws {
        let root = try makeTempDirectory(prefix: "HasherCancel")
        defer { try? FileManager.default.removeItem(at: root) }

        let url = try writeBytes(Data(repeating: 0x41, count: 8192), to: "doc.md", in: root)
        let task = Task<Result<String, Error>, Never> {
            do {
                let hash = try DocumentRevisionHasher.sha256Hex(ofFileAt: url, chunkSize: 1024)
                return .success(hash)
            } catch {
                return .failure(error)
            }
        }
        task.cancel()
        let result = await task.value
        if case .failure(let error) = result {
            XCTAssertEqual(error as? LibraryScanError, .cancelled)
        } else {
            // If the tiny file finished before cancellation took effect, test explicit pre-cancelled task.
            let preCancelled = Task<Result<String, Error>, Never> {
                withUnsafeCurrentTask { $0?.cancel() }
                do {
                    return .success(try DocumentRevisionHasher.sha256Hex(ofFileAt: url, chunkSize: 1024))
                } catch {
                    return .failure(error)
                }
            }
            if case .failure(let err) = await preCancelled.value {
                XCTAssertEqual(err as? LibraryScanError, .cancelled)
            } else {
                XCTFail("Expected cancelled task to throw LibraryScanError.cancelled")
            }
        }
    }

    // MARK: - File Identity & Shared Exclusion Matching

    func testFileIdentityMatchesFileManagerAndRejectsDirectoriesAndSymlinks() throws {
        let root = try makeTempDirectory(prefix: "FileIdentity")
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = try writeBytes(Data("# Hello\n".utf8), to: "Hello.md", in: root)
        let symlinkURL = root.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: fileURL)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.resolvingSymlinksInPath().path)
        let expectedSys = (attrs[.systemNumber] as? NSNumber)?.uint64Value
        let expectedFile = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value

        let identity = LibraryFileSystem.fileIdentity(of: fileURL)
        XCTAssertNotNil(identity)
        XCTAssertEqual(identity?.systemNumber, expectedSys)
        XCTAssertEqual(identity?.fileNumber, expectedFile)

        // Directories and symlinks must return nil from fileIdentity(of:).
        XCTAssertNil(LibraryFileSystem.fileIdentity(of: root))
        XCTAssertNil(LibraryFileSystem.fileIdentity(of: symlinkURL))

        // Directory identity remains intact.
        XCTAssertNotNil(LibraryFileSystem.filesystemIdentity(of: root))
    }

    func testSharedExclusionMatchingCoversDefaultPathsSubpathsAndGlobs() throws {
        let exclusions = LibraryRecord.defaultExclusions + [
            " docs/generated/ ",
            "*.draft.md",
            "notes/private/*.html",
            "IGNORE_ME.md"
        ]

        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: ".git/HEAD", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: ".hidden.md", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "sub/.secret/note.md", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "node_modules/pkg/README.md", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "sub/build/out.md", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "docs/generated", exclusions: exclusions, isDirectory: true))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "docs/generated/api.md", exclusions: exclusions))
        XCTAssertFalse(LibraryFileSystem.isPathExcluded(relativePath: "docs/generated-v2/api.md", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "ideas/spec.draft.md", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "notes/private/report.html", exclusions: exclusions))
        XCTAssertFalse(LibraryFileSystem.isPathExcluded(relativePath: "notes/public/report.html", exclusions: exclusions))
        XCTAssertTrue(LibraryFileSystem.isPathExcluded(relativePath: "deep/IGNORE_ME.md", exclusions: exclusions))
        XCTAssertFalse(LibraryFileSystem.isPathExcluded(relativePath: "docs/Guide.md", exclusions: exclusions))
    }

    // MARK: - Baseline Codable Round-Trip

    func testLibraryBaselineCodableRoundTripPreservesIdentityAndRevisionMetadata() throws {
        let libID = UUID()
        let otherLibID = UUID()

        let m1 = makeMetadata(
            libraryID: libID,
            path: "docs/Guide.md",
            content: "# Guide\n",
            identity: FilesystemIdentity(systemNumber: 16_777_220, fileNumber: 9001)
        )
        let m2 = makeMetadata(
            libraryID: libID,
            path: "Index.md",
            content: "# Index\n",
            identity: nil
        )
        let foreign = makeMetadata(
            libraryID: otherLibID,
            path: "Foreign.md",
            content: "# Foreign\n",
            identity: FilesystemIdentity(systemNumber: 1, fileNumber: 2)
        )

        let baseline = LibraryBaseline(libraryID: libID, metadata: [m1, m2, foreign])
        XCTAssertEqual(baseline.documents.count, 2)
        XCTAssertNil(baseline.documents[foreign.documentID])

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(baseline)
        let decoded = try JSONDecoder().decode(LibraryBaseline.self, from: data)

        XCTAssertEqual(decoded, baseline)
        XCTAssertEqual(decoded.documents[m1.documentID]?.filesystemIdentity, FilesystemIdentity(systemNumber: 16_777_220, fileNumber: 9001))
        XCTAssertNil(decoded.documents[m2.documentID]?.filesystemIdentity)
    }

    // MARK: - Reconciliation Semantics & Unambiguous Renames

    func testReconciliationDetectsAddedModifiedRemovedAndIgnoresSameContentInodeChange() {
        let libID = UUID()
        let unchanged = makeMetadata(libraryID: libID, path: "Keep.md", content: "same", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 10))
        let unchangedAtomic = makeMetadata(libraryID: libID, path: "Keep.md", content: "same", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 99))
        let editedBefore = makeMetadata(libraryID: libID, path: "Edit.md", content: "v1", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 20))
        let editedAfter = makeMetadata(libraryID: libID, path: "Edit.md", content: "v2", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 20))
        let deleted = makeMetadata(libraryID: libID, path: "Gone.md", content: "old", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 30))
        let added = makeMetadata(libraryID: libID, path: "New.md", content: "brand new", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 40))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                unchanged.documentID: unchanged,
                editedBefore.documentID: editedBefore,
                deleted.documentID: deleted
            ],
            current: [
                unchangedAtomic.documentID: unchangedAtomic,
                editedAfter.documentID: editedAfter,
                added.documentID: added
            ]
        )

        XCTAssertEqual(result.added, [added.documentID])
        XCTAssertEqual(result.modified, [editedAfter.documentID])
        XCTAssertEqual(result.removed, [deleted.documentID])
        XCTAssertTrue(result.renamed.isEmpty)
        XCTAssertTrue(result.hasChanges)
    }

    func testReconciliationUnambiguousIdentityRenameIncludingSimultaneousEdit() {
        let libID = UUID()
        let pureMoveOld = makeMetadata(libraryID: libID, path: "old/Note.md", content: "note body", identity: FilesystemIdentity(systemNumber: 7, fileNumber: 101))
        let pureMoveNew = makeMetadata(libraryID: libID, path: "new/Note.md", content: "note body", identity: FilesystemIdentity(systemNumber: 7, fileNumber: 101))

        let editMoveOld = makeMetadata(libraryID: libID, path: "Draft.md", content: "draft v1", identity: FilesystemIdentity(systemNumber: 7, fileNumber: 202))
        let editMoveNew = makeMetadata(libraryID: libID, path: "Final.md", content: "final v2", identity: FilesystemIdentity(systemNumber: 7, fileNumber: 202))

        // Even an empty file moved in-place preserves its inode and matches unambiguously.
        let emptyMoveOld = makeMetadata(libraryID: libID, path: "EmptyA.md", content: "", identity: FilesystemIdentity(systemNumber: 7, fileNumber: 303))
        let emptyMoveNew = makeMetadata(libraryID: libID, path: "EmptyB.md", content: "", identity: FilesystemIdentity(systemNumber: 7, fileNumber: 303))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                pureMoveOld.documentID: pureMoveOld,
                editMoveOld.documentID: editMoveOld,
                emptyMoveOld.documentID: emptyMoveOld
            ],
            current: [
                pureMoveNew.documentID: pureMoveNew,
                editMoveNew.documentID: editMoveNew,
                emptyMoveNew.documentID: emptyMoveNew
            ]
        )

        XCTAssertTrue(result.added.isEmpty)
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertEqual(result.renamed, [
            pureMoveOld.documentID: pureMoveNew.documentID,
            editMoveOld.documentID: editMoveNew.documentID,
            emptyMoveOld.documentID: emptyMoveNew.documentID
        ])
        XCTAssertEqual(result.renamedFrom[pureMoveNew.documentID], pureMoveOld.documentID)
        XCTAssertEqual(result.modified, [editMoveNew.documentID])
    }

    func testReconciliationContentRevisionFallbackAndAmbiguityGuards() {
        let libID = UUID()

        // 1. Unique non-empty content with new inode (copy-delete or cold-start without inode) -> unambiguous rename.
        let copyOld = makeMetadata(libraryID: libID, path: "A.md", content: "unique alpha content", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 11))
        let copyNew = makeMetadata(libraryID: libID, path: "B.md", content: "unique alpha content", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 12))

        // 2. Ambiguous 1-to-2 content match -> must NOT guess rename.
        let ambigOld = makeMetadata(libraryID: libID, path: "DupSrc.md", content: "duplicated text", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 21))
        let ambigNew1 = makeMetadata(libraryID: libID, path: "DupDst1.md", content: "duplicated text", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 22))
        let ambigNew2 = makeMetadata(libraryID: libID, path: "DupDst2.md", content: "duplicated text", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 23))

        // 3. Content also exists in a surviving document -> must NOT claim rename.
        let survivor = makeMetadata(libraryID: libID, path: "Template.md", content: "shared template", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 31))
        let deletedCopy = makeMetadata(libraryID: libID, path: "OldCopy.md", content: "shared template", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 32))
        let createdCopy = makeMetadata(libraryID: libID, path: "NewCopy.md", content: "shared template", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 33))

        // 4. Empty file deleted + new empty file with different inode -> must NOT claim rename.
        let emptyDel = makeMetadata(libraryID: libID, path: "ZeroOld.md", content: "", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 41))
        let emptyAdd = makeMetadata(libraryID: libID, path: "ZeroNew.md", content: "", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 42))

        // 5. Hard-link identity still present in a surviving document -> must NOT claim inode rename.
        let hardLinkSurvivor = makeMetadata(libraryID: libID, path: "HardKeep.md", content: "hl", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 50))
        let hardLinkOld = makeMetadata(libraryID: libID, path: "HardOld.md", content: "hl", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 50))
        let hardLinkNew = makeMetadata(libraryID: libID, path: "HardNew.md", content: "hl", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 50))

        // 6. Cross-format copy-delete (.md -> .html) with different inode -> must NOT claim rename.
        let mdOld = makeMetadata(libraryID: libID, path: "Doc.md", content: "<p>same bytes</p>", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 61))
        let htmlNew = makeMetadata(libraryID: libID, path: "Doc.html", content: "<p>same bytes</p>", identity: FilesystemIdentity(systemNumber: 1, fileNumber: 62))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                copyOld.documentID: copyOld,
                ambigOld.documentID: ambigOld,
                survivor.documentID: survivor,
                deletedCopy.documentID: deletedCopy,
                emptyDel.documentID: emptyDel,
                hardLinkSurvivor.documentID: hardLinkSurvivor,
                hardLinkOld.documentID: hardLinkOld,
                mdOld.documentID: mdOld
            ],
            current: [
                copyNew.documentID: copyNew,
                ambigNew1.documentID: ambigNew1,
                ambigNew2.documentID: ambigNew2,
                survivor.documentID: survivor,
                createdCopy.documentID: createdCopy,
                emptyAdd.documentID: emptyAdd,
                hardLinkSurvivor.documentID: hardLinkSurvivor,
                hardLinkNew.documentID: hardLinkNew,
                htmlNew.documentID: htmlNew
            ]
        )

        XCTAssertEqual(result.renamed, [copyOld.documentID: copyNew.documentID])
        XCTAssertEqual(Set(result.removed), [
            ambigOld.documentID,
            deletedCopy.documentID,
            emptyDel.documentID,
            hardLinkOld.documentID,
            mdOld.documentID
        ])
        XCTAssertEqual(Set(result.added), [
            ambigNew1.documentID,
            ambigNew2.documentID,
            createdCopy.documentID,
            emptyAdd.documentID,
            hardLinkNew.documentID,
            htmlNew.documentID
        ])
        XCTAssertTrue(result.modified.isEmpty)
    }
}
