import CryptoKit
import Foundation
@testable import NeonInkCore
import XCTest

final class LibraryReconciliationTests: XCTestCase {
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

    func testExcludedOriginalAndNewHardLinkDoNotPublishARename() async throws {
        let root = try makeTempDirectory(prefix: "ExcludedLink")
        defer { try? FileManager.default.removeItem(at: root) }
        var library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let source = try writeUTF8("Private", to: "Private/A.md", in: root)
        let visible = try writeUTF8("Visible", to: "Visible.md", in: root)
        let scanner = LibrarySnapshotScanner()
        let before = try await scanner.scanSnapshot(for: library).get()
        try FileManager.default.linkItem(at: source, to: root.appendingPathComponent("B.md"))
        try FileManager.default.moveItem(at: visible, to: root.appendingPathComponent("Moved.md"))
        library.exclusions = ["Private"]

        let after = try await scanner.scanAndReconcile(library, against: before).get()
        let changes = try XCTUnwrap(after.reconciliation)
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: path) }
        let identity = try XCTUnwrap(before.documents[id("Private/A.md")]?.filesystemIdentity)
        XCTAssertEqual(after.snapshot.documents[id("B.md")]?.filesystemIdentity, identity)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(changes.renamed, [id("Visible.md"): id("Moved.md")])
        XCTAssertEqual(changes.added, [id("B.md")])
        XCTAssertEqual(changes.removed, [id("Private/A.md")])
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

    func testStreamingSHA256RejectsAnAlreadyCancelledTask() async throws {
        let root = try makeTempDirectory(prefix: "HasherCancel")
        defer { try? FileManager.default.removeItem(at: root) }

        let url = try writeBytes(Data(repeating: 0x41, count: 8192), to: "doc.md", in: root)
        let preCancelled = Task<Result<String, Error>, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                return .success(try DocumentRevisionHasher.sha256Hex(ofFileAt: url, chunkSize: 1024))
            } catch {
                return .failure(error)
            }
        }
        guard case .failure(let error) = await preCancelled.value else {
            return XCTFail("Expected cancelled task to throw LibraryScanError.cancelled")
        }
        XCTAssertEqual(error as? LibraryScanError, .cancelled)
    }

    func testStreamingSHA256StopsBetweenChunksWhenCancelled() async throws {
        let root = try makeTempDirectory(prefix: "HasherCancelMidRead")
        defer { try? FileManager.default.removeItem(at: root) }

        let bytes = 8192
        let handle = try FileHandle(forReadingFrom: writeBytes(Data(repeating: 0x41, count: bytes), to: "doc.md", in: root))
        defer { try? handle.close() }
        let descriptor = handle.fileDescriptor

        // The callback runs on the hashing thread, so cancellation always lands between two reads.
        let (error, chunks) = await Task { () -> (LibraryScanError?, Int) in
            var chunks = 0
            do {
                _ = try DocumentRevisionHasher.sha256Hex(fileDescriptor: descriptor, chunkSize: 1024, maxBytes: bytes) {
                    chunks += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return (nil, chunks)
            } catch {
                return (error as? LibraryScanError, chunks)
            }
        }.value
        XCTAssertEqual(error, .cancelled)
        XCTAssertEqual(chunks, 1, "A cancelled hash must not read another chunk")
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

    func testSharedExclusionMatchingCoversDefaultPathsSubpathsAndGlobs() {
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

    func testReconciliationOverwriteMoveIntoExistingPath() {
        let libID = UUID()

        // 1. Pure overwrite: mv A.md B.md (B's old inode is gone; A's inode now lives at B).
        let srcA = makeMetadata(libraryID: libID, path: "A.md", content: "alpha", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 101))
        let dstBPrev = makeMetadata(libraryID: libID, path: "B.md", content: "beta", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 102))
        let dstBCur = makeMetadata(libraryID: libID, path: "B.md", content: "alpha", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 101))

        // 2. Overwrite + simultaneous content edit: mv C.md D.md and edit D.md.
        let srcC = makeMetadata(libraryID: libID, path: "C.md", content: "gamma-v1", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 201))
        let dstDPrev = makeMetadata(libraryID: libID, path: "D.md", content: "delta", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 202))
        let dstDCur = makeMetadata(libraryID: libID, path: "D.md", content: "gamma-v2", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 201))

        // 3. Same-content overwrite: mv E.md F.md when E and F already had identical content.
        let srcE = makeMetadata(libraryID: libID, path: "E.md", content: "identical", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 301))
        let dstFPrev = makeMetadata(libraryID: libID, path: "F.md", content: "identical", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 302))
        let dstFCur = makeMetadata(libraryID: libID, path: "F.md", content: "identical", identity: FilesystemIdentity(systemNumber: 3, fileNumber: 301))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                srcA.documentID: srcA,
                dstBPrev.documentID: dstBPrev,
                srcC.documentID: srcC,
                dstDPrev.documentID: dstDPrev,
                srcE.documentID: srcE,
                dstFPrev.documentID: dstFPrev
            ],
            current: [
                dstBCur.documentID: dstBCur,
                dstDCur.documentID: dstDCur,
                dstFCur.documentID: dstFCur
            ]
        )

        XCTAssertEqual(result.renamed, [
            srcA.documentID: dstBCur.documentID,
            srcC.documentID: dstDCur.documentID,
            srcE.documentID: dstFCur.documentID
        ])
        XCTAssertTrue(result.added.isEmpty)
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertEqual(result.modified, [dstDCur.documentID])
        XCTAssertTrue(result.hasChanges)
    }

    func testReconciliationSwapsAndRotationCycles() {
        let libID = UUID()

        // 1. Pure swap A <-> B.
        let aPrev = makeMetadata(libraryID: libID, path: "A.md", content: "doc A", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 10))
        let bPrev = makeMetadata(libraryID: libID, path: "B.md", content: "doc B", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 20))
        let aCur = makeMetadata(libraryID: libID, path: "A.md", content: "doc B", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 20))
        let bCur = makeMetadata(libraryID: libID, path: "B.md", content: "doc A", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 10))

        // 2. Swap C <-> D where C is also edited during the swap.
        let cPrev = makeMetadata(libraryID: libID, path: "C.md", content: "doc C v1", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 30))
        let dPrev = makeMetadata(libraryID: libID, path: "D.md", content: "doc D", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 40))
        let cCur = makeMetadata(libraryID: libID, path: "C.md", content: "doc D", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 40))
        let dCur = makeMetadata(libraryID: libID, path: "D.md", content: "doc C v2", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 30))

        // 3. Three-file rotation cycle P -> Q -> R -> P.
        let pPrev = makeMetadata(libraryID: libID, path: "P.md", content: "p", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 50))
        let qPrev = makeMetadata(libraryID: libID, path: "Q.md", content: "q", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 60))
        let rPrev = makeMetadata(libraryID: libID, path: "R.md", content: "r", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 70))
        let pCur = makeMetadata(libraryID: libID, path: "P.md", content: "r", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 70))
        let qCur = makeMetadata(libraryID: libID, path: "Q.md", content: "p", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 50))
        let rCur = makeMetadata(libraryID: libID, path: "R.md", content: "q", identity: FilesystemIdentity(systemNumber: 4, fileNumber: 60))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                aPrev.documentID: aPrev,
                bPrev.documentID: bPrev,
                cPrev.documentID: cPrev,
                dPrev.documentID: dPrev,
                pPrev.documentID: pPrev,
                qPrev.documentID: qPrev,
                rPrev.documentID: rPrev
            ],
            current: [
                aCur.documentID: aCur,
                bCur.documentID: bCur,
                cCur.documentID: cCur,
                dCur.documentID: dCur,
                pCur.documentID: pCur,
                qCur.documentID: qCur,
                rCur.documentID: rCur
            ]
        )

        XCTAssertEqual(result.renamed, [
            aPrev.documentID: bCur.documentID,
            bPrev.documentID: aCur.documentID,
            cPrev.documentID: dCur.documentID,
            dPrev.documentID: cCur.documentID,
            pPrev.documentID: qCur.documentID,
            qPrev.documentID: rCur.documentID,
            rPrev.documentID: pCur.documentID
        ])
        XCTAssertTrue(result.added.isEmpty)
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertEqual(result.modified, [dCur.documentID])
    }

    func testReconciliationRenameChains() {
        let libID = UUID()

        // 1. Open chain A -> B -> C (B is in commonKeys, A edited during A -> B).
        let aPrev = makeMetadata(libraryID: libID, path: "A.md", content: "a-v1", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 11))
        let bPrev = makeMetadata(libraryID: libID, path: "B.md", content: "b-v1", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 12))
        let bCur = makeMetadata(libraryID: libID, path: "B.md", content: "a-v2", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 11))
        let cCur = makeMetadata(libraryID: libID, path: "C.md", content: "b-v1", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 12))

        // 2. Chain terminating in overwrite: X -> Y -> Z (Z previously existed with a different inode).
        let xPrev = makeMetadata(libraryID: libID, path: "X.md", content: "x", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 21))
        let yPrev = makeMetadata(libraryID: libID, path: "Y.md", content: "y", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 22))
        let zPrev = makeMetadata(libraryID: libID, path: "Z.md", content: "z-old", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 23))
        let yCur = makeMetadata(libraryID: libID, path: "Y.md", content: "x", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 21))
        let zCur = makeMetadata(libraryID: libID, path: "Z.md", content: "y", identity: FilesystemIdentity(systemNumber: 5, fileNumber: 22))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                aPrev.documentID: aPrev,
                bPrev.documentID: bPrev,
                xPrev.documentID: xPrev,
                yPrev.documentID: yPrev,
                zPrev.documentID: zPrev
            ],
            current: [
                bCur.documentID: bCur,
                cCur.documentID: cCur,
                yCur.documentID: yCur,
                zCur.documentID: zCur
            ]
        )

        XCTAssertEqual(result.renamed, [
            aPrev.documentID: bCur.documentID,
            bPrev.documentID: cCur.documentID,
            xPrev.documentID: yCur.documentID,
            yPrev.documentID: zCur.documentID
        ])
        XCTAssertTrue(result.added.isEmpty)
        XCTAssertTrue(result.removed.isEmpty)
        XCTAssertEqual(result.modified, [bCur.documentID])
    }

    func testReconciliationVacatedPathReuseAndOrdinaryAtomicSaves() {
        let libID = UUID()

        // 1. Move Slot.md -> OldSlot.md (same inode, edited) AND create a brand-new file at Slot.md.
        let slotPrev = makeMetadata(libraryID: libID, path: "Slot.md", content: "original v1", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 101))
        let movedSlotCur = makeMetadata(libraryID: libID, path: "OldSlot.md", content: "original v2", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 101))
        let brandNewSlotCur = makeMetadata(libraryID: libID, path: "Slot.md", content: "brand new doc", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 201))

        // 2. Ordinary external atomic save in place (new inode, new content) -> modified, NOT renamed.
        let atomicPrev = makeMetadata(libraryID: libID, path: "Atomic.md", content: "v1", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 102))
        let atomicCur = makeMetadata(libraryID: libID, path: "Atomic.md", content: "v2", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 202))

        // 3. Same-content atomic save in place (new inode, same content) -> untouched, NOT modified or renamed.
        let atomicSamePrev = makeMetadata(libraryID: libID, path: "AtomicSame.md", content: "unchanged", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 103))
        let atomicSameCur = makeMetadata(libraryID: libID, path: "AtomicSame.md", content: "unchanged", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 203))

        // 4. Unrelated deleted file whose content matches the atomically saved file -> must NOT become a rename.
        let unrelatedDeleted = makeMetadata(libraryID: libID, path: "Gone.md", content: "v2", identity: FilesystemIdentity(systemNumber: 6, fileNumber: 104))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                slotPrev.documentID: slotPrev,
                atomicPrev.documentID: atomicPrev,
                atomicSamePrev.documentID: atomicSamePrev,
                unrelatedDeleted.documentID: unrelatedDeleted
            ],
            current: [
                movedSlotCur.documentID: movedSlotCur,
                brandNewSlotCur.documentID: brandNewSlotCur,
                atomicCur.documentID: atomicCur,
                atomicSameCur.documentID: atomicSameCur
            ]
        )

        XCTAssertEqual(result.renamed, [slotPrev.documentID: movedSlotCur.documentID])
        XCTAssertEqual(result.added, [brandNewSlotCur.documentID])
        XCTAssertEqual(result.removed, [unrelatedDeleted.documentID])
        XCTAssertEqual(Set(result.modified), [atomicCur.documentID, movedSlotCur.documentID])
    }

    func testReconciliationCommonPathAmbiguityHardLinksMissingIdentityAndCrossFormatGuards() {
        let libID = UUID()

        // 1. Hard-link overwrite: H1 and H2 share inode 50; H2 moves onto Target (inode 60) while H1 remains.
        let h1 = makeMetadata(libraryID: libID, path: "H1.md", content: "shared-hl", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 50))
        let h2 = makeMetadata(libraryID: libID, path: "H2.md", content: "shared-hl", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 50))
        let hlTargetPrev = makeMetadata(libraryID: libID, path: "Target.md", content: "target-old", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 60))
        let hlTargetCur = makeMetadata(libraryID: libID, path: "Target.md", content: "shared-hl", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 50))

        // 2. Hard-link creation over existing path: ln -f LinkSrc.md LinkDst.md (both share inode 70 in current).
        let linkSrc = makeMetadata(libraryID: libID, path: "LinkSrc.md", content: "link-src", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 70))
        let linkDstPrev = makeMetadata(libraryID: libID, path: "LinkDst.md", content: "link-dst-old", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 71))
        let linkDstCur = makeMetadata(libraryID: libID, path: "LinkDst.md", content: "link-src", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 70))

        // 3. Hard-link ambiguity where one link disappears and the other is atomically replaced while a new path takes the old inode.
        let h3 = makeMetadata(libraryID: libID, path: "H3.md", content: "hl-pair", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 80))
        let h4Prev = makeMetadata(libraryID: libID, path: "H4.md", content: "hl-pair", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 80))
        let h4Cur = makeMetadata(libraryID: libID, path: "H4.md", content: "h4-replaced", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 81))
        let hNew = makeMetadata(libraryID: libID, path: "HNew.md", content: "hl-pair", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 80))

        // 4. Missing previous identity at destination path -> cannot confirm identity changed; must NOT rename.
        let nilDstSrc = makeMetadata(libraryID: libID, path: "NilDstSrc.md", content: "nil-dst-src", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 90))
        let nilDstPrev = makeMetadata(libraryID: libID, path: "NilDst.md", content: "nil-dst-old", identity: nil)
        let nilDstCur = makeMetadata(libraryID: libID, path: "NilDst.md", content: "nil-dst-src", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 90))

        // 5. Missing current identity at source path -> cannot confirm source moved out; must NOT rename.
        let nilSrcPrev = makeMetadata(libraryID: libID, path: "NilSrc.md", content: "nil-src", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 95))
        let nilSrcCur = makeMetadata(libraryID: libID, path: "NilSrc.md", content: "nil-src-new", identity: nil)
        let nilSrcAppeared = makeMetadata(libraryID: libID, path: "NilSrcCopy.md", content: "nil-src", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 95))

        // 6. Cross-format swap (.md <-> .html) -> must NOT rename across formats.
        let mdPrev = makeMetadata(libraryID: libID, path: "Cross.md", content: "md-body", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 110))
        let htmlPrev = makeMetadata(libraryID: libID, path: "Cross.html", content: "<p>html</p>", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 111))
        let mdCur = makeMetadata(libraryID: libID, path: "Cross.md", content: "<p>html</p>", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 111))
        let htmlCur = makeMetadata(libraryID: libID, path: "Cross.html", content: "md-body", identity: FilesystemIdentity(systemNumber: 8, fileNumber: 110))

        let result = LibraryReconciler.reconcile(
            libraryID: libID,
            previous: [
                h1.documentID: h1,
                h2.documentID: h2,
                hlTargetPrev.documentID: hlTargetPrev,
                linkSrc.documentID: linkSrc,
                linkDstPrev.documentID: linkDstPrev,
                h3.documentID: h3,
                h4Prev.documentID: h4Prev,
                nilDstSrc.documentID: nilDstSrc,
                nilDstPrev.documentID: nilDstPrev,
                nilSrcPrev.documentID: nilSrcPrev,
                mdPrev.documentID: mdPrev,
                htmlPrev.documentID: htmlPrev
            ],
            current: [
                h1.documentID: h1,
                hlTargetCur.documentID: hlTargetCur,
                linkSrc.documentID: linkSrc,
                linkDstCur.documentID: linkDstCur,
                h4Cur.documentID: h4Cur,
                hNew.documentID: hNew,
                nilDstCur.documentID: nilDstCur,
                nilSrcCur.documentID: nilSrcCur,
                nilSrcAppeared.documentID: nilSrcAppeared,
                mdCur.documentID: mdCur,
                htmlCur.documentID: htmlCur
            ]
        )

        XCTAssertTrue(result.renamed.isEmpty)
        XCTAssertEqual(Set(result.removed), [
            h2.documentID,
            h3.documentID,
            nilDstSrc.documentID
        ])
        XCTAssertEqual(Set(result.added), [
            hNew.documentID,
            nilSrcAppeared.documentID
        ])
        XCTAssertEqual(Set(result.modified), [
            hlTargetCur.documentID,
            linkDstCur.documentID,
            h4Cur.documentID,
            nilDstCur.documentID,
            nilSrcCur.documentID,
            mdCur.documentID,
            htmlCur.documentID
        ])
    }
}
