import Darwin
import Foundation
@testable import NeonInkCore
import os
import XCTest

final class HumanIOAndWriteTransactionTests: XCTestCase {
    private var tempRoot: URL!
    private var libraryRoot: URL!
    private var stateURL: URL!
    private var library: LibraryRecord!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkHumanIOAndWriteTxTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base

        libraryRoot = base.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)

        let stateDir = base.appendingPathComponent("AppState", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        stateURL = stateDir.appendingPathComponent("state.json", isDirectory: false)

        let rootIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: libraryRoot))
        library = LibraryRecord(
            id: UUID(),
            displayName: "Workspace",
            rootPath: libraryRoot.path,
            rootIdentity: rootIdentity
        )
        try persistLibraries([library])
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    @discardableResult
    private func writeBytes(_ data: Data, relativePath: String) throws -> URL {
        let url = libraryRoot.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    private func persistLibraries(
        _ libraries: [LibraryRecord],
        baselines: [UUID: LibraryBaseline] = [:]
    ) throws {
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(
            AppStateSnapshot(
                libraries: libraries,
                libraryBaselines: baselines
            )
        )
    }

    private func lstatIdentityAndMtime(at url: URL) throws -> (identity: FilesystemIdentity, modifiedAt: Date) {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let identity = FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
        let modifiedAt = Date(
            timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)
                + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )
        return (identity, modifiedAt)
    }

    private func setMtime(_ date: Date, at url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func supportsDataWriteGenCount(at url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        return PinnedFileAccess.dataWriteGenerationCount(forFD: fd) != nil
    }

    // MARK: - F16: Read Data, Identity & Mtime Come From Same Descriptor

    func testReadCapturesLeafIdentityAndMtimeFromSameDescriptorDuringAtomicSwap() throws {
        let lib = library!
        let originalBytes = Data("# Plan\n\nOriginal version from inode A.\n".utf8)
        let replacementBytes = Data("# Plan\n\nCompeting agent version from inode B.\n".utf8)
        let fileURL = try writeBytes(originalBytes, relativePath: "notes/plan.md")

        let pastDate = Date(timeIntervalSince1970: 1_700_000_000)
        try setMtime(pastDate, at: fileURL)
        let originalStat = try lstatIdentityAndMtime(at: fileURL)

        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let replacementStatBox = OSAllocatedUnfairLock<(FilesystemIdentity, Date)?>(initialState: nil)

        let readResult = try HumanMarkdownReadService.read(
            library: lib,
            path: "notes/plan.md",
            maxBytes: 1024 * 1024,
            reauthorize: {
                let count = callCount.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 2 {
                    // Atomically replace notes/plan.md with a brand-new inode and newer mtime
                    // right after readRegularFileBounded returns.
                    let tempURL = fileURL.deletingLastPathComponent()
                        .appendingPathComponent(".swap-\(UUID().uuidString).tmp", isDirectory: false)
                    try replacementBytes.write(to: tempURL)
                    let newerDate = Date(timeIntervalSince1970: 1_750_000_000)
                    try FileManager.default.setAttributes([.modificationDate: newerDate], ofItemAtPath: tempURL.path)
                    guard Darwin.rename(tempURL.path, fileURL.path) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                    var st = stat()
                    if Darwin.lstat(fileURL.path, &st) == 0 {
                        let identity = FilesystemIdentity(
                            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
                            fileNumber: UInt64(st.st_ino)
                        )
                        let modifiedAt = Date(
                            timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)
                                + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
                        )
                        replacementStatBox.withLock { $0 = (identity, modifiedAt) }
                    }
                }
                return lib
            }
        )

        let replacementStat = try XCTUnwrap(replacementStatBox.withLock { $0 })
        XCTAssertNotEqual(originalStat.identity, replacementStat.0)

        // Bytes, revision, inode identity, and mtime must all match the original read descriptor.
        XCTAssertEqual(readResult.data, originalBytes)
        XCTAssertEqual(readResult.revision, DocumentRevisionHasher.sha256Hex(data: originalBytes))
        XCTAssertEqual(readResult.filesystemIdentity, originalStat.identity)
        XCTAssertNotEqual(readResult.filesystemIdentity, replacementStat.0)

        let returnedMtime = try XCTUnwrap(readResult.modifiedAt)
        XCTAssertEqual(returnedMtime.timeIntervalSince1970, originalStat.modifiedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNotEqual(returnedMtime.timeIntervalSince1970, replacementStat.1.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - F46: Lightweight State Registration Reauthorizer & Fresh In-Lock Checks

    func testStateReauthorizerParsesStateOncePerReadAndSaveWhenUnchanged() throws {
        // Populate state.json with heavy reading positions, bookmark data, and baselines
        // to verify lightweight registration-only decoding ignores unrelated state payloads.
        var heavyReadingPositions: [String: ReadingAnchor] = [:]
        var baselineMetadata: [DocumentRevisionMetadata] = []
        for idx in 0..<250 {
            let relPath = "archive/doc-\(idx).md"
            heavyReadingPositions[relPath] = ReadingAnchor(characterOffset: idx * 42, scrollFraction: 0.5)
            baselineMetadata.append(
                DocumentRevisionMetadata(
                    documentID: DocumentID(libraryID: library.id, relativePath: relPath),
                    revision: DocumentRevisionHasher.emptyContentRevision,
                    fileSize: 1024
                )
            )
        }
        let heavyLibrary = LibraryRecord(
            id: library.id,
            displayName: library.displayName,
            rootPath: library.rootPath,
            bookmarkData: Data(repeating: 0xAB, count: 4096),
            exclusions: library.exclusions,
            lastDocumentPath: "notes/plan.md",
            readingPositions: heavyReadingPositions,
            rootIdentity: library.rootIdentity
        )
        try persistLibraries(
            [heavyLibrary],
            baselines: [heavyLibrary.id: LibraryBaseline(libraryID: heavyLibrary.id, metadata: baselineMetadata)]
        )

        let initialBytes = Data("# Plan\n\nInitial.\n".utf8)
        let updatedBytes = Data("# Plan\n\nUpdated.\n".utf8)
        _ = try writeBytes(initialBytes, relativePath: "notes/plan.md")

        let hasGenCount = supportsDataWriteGenCount(at: stateURL)

        let readParses = OSAllocatedUnfairLock(initialState: 0)
        let readReauthorize = HumanMarkdownReadService.makeStateReauthorizerInternal(
            libraryID: heavyLibrary.id,
            stateURL: stateURL,
            onStateParse: { readParses.withLock { $0 += 1 } }
        )
        let readResult = try HumanMarkdownReadService.read(
            library: heavyLibrary,
            path: "notes/plan.md",
            maxBytes: 1024 * 1024,
            reauthorize: readReauthorize
        )
        XCTAssertEqual(readResult.data, initialBytes)
        if hasGenCount {
            XCTAssertEqual(readParses.withLock { $0 }, 1, "Unchanged state.json should parse once across pre/post read checks.")
        }

        let saveParses = OSAllocatedUnfairLock(initialState: 0)
        let saveReauthorize = HumanMarkdownReadService.makeStateReauthorizerInternal(
            libraryID: heavyLibrary.id,
            stateURL: stateURL,
            onStateParse: { saveParses.withLock { $0 += 1 } }
        )
        let saveResult = try HumanMarkdownSaveService.save(
            library: heavyLibrary,
            path: "notes/plan.md",
            expectedRevision: readResult.revision,
            data: updatedBytes,
            stateURL: stateURL,
            reauthorize: saveReauthorize
        )
        XCTAssertTrue(saveResult.applied)
        if hasGenCount {
            XCTAssertEqual(saveParses.withLock { $0 }, 1, "Unchanged state.json should parse once across pre-lock, in-lock, and pre-commit checks.")
        }
    }

    func testStateReauthorizerDetectsMidFlightAtomicAndInPlaceChangesInLock() throws {
        let lib = library!
        let initialBytes = Data("# Plan\n\nInitial.\n".utf8)
        let updatedBytes = Data("# Plan\n\nBlocked.\n".utf8)
        let fileURL = try writeBytes(initialBytes, relativePath: "notes/plan.md")
        let initialRevision = DocumentRevisionHasher.sha256Hex(data: initialBytes)

        // 1. Mid-flight atomic state.json update adding an exclusion while holding the write lock.
        let parseCount = OSAllocatedUnfairLock(initialState: 0)
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizerInternal(
            libraryID: lib.id,
            stateURL: stateURL,
            onStateParse: { parseCount.withLock { $0 += 1 } }
        )

        var excludedLib = lib
        excludedLib.exclusions.append("notes")
        let updatedExcludedLib = excludedLib
        let localStateURL = stateURL!

        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "notes/plan.md",
                expectedRevision: initialRevision,
                data: updatedBytes,
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(afterLockAcquired: {
                    let persistence = PersistenceStore(fileURL: localStateURL)
                    try persistence.save(AppStateSnapshot(libraries: [updatedExcludedLib]))
                }),
                reauthorize: reauthorize
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: "notes/plan.md"))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), initialBytes)
        XCTAssertGreaterThanOrEqual(parseCount.withLock { $0 }, 2)

        // 2. Same-inode, same-size in-place overwrite of state.json must still invalidate the cache.
        var alphaLib = lib
        alphaLib.exclusions = ["draft"]
        try persistLibraries([alphaLib])

        let inPlaceParses = OSAllocatedUnfairLock(initialState: 0)
        let inPlaceReauthorize = HumanMarkdownReadService.makeStateReauthorizerInternal(
            libraryID: lib.id,
            stateURL: stateURL,
            onStateParse: { inPlaceParses.withLock { $0 += 1 } }
        )

        let firstRecord = try inPlaceReauthorize()
        XCTAssertEqual(firstRecord.exclusions, ["draft"])

        let rawState = try Data(contentsOf: stateURL)
        let rawString = try XCTUnwrap(String(data: rawState, encoding: .utf8))
        let mutatedString = rawString.replacingOccurrences(of: "\"draft\"", with: "\"notes\"")
        let mutatedData = Data(mutatedString.utf8)
        XCTAssertEqual(mutatedData.count, rawState.count)

        let fd = Darwin.open(stateURL.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { _ = Darwin.close(fd) } }
        mutatedData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let written = Darwin.pwrite(fd, base, raw.count, 0)
            XCTAssertEqual(written, raw.count)
        }

        let secondRecord = try inPlaceReauthorize()
        XCTAssertEqual(secondRecord.exclusions, ["notes"])
        XCTAssertGreaterThanOrEqual(inPlaceParses.withLock { $0 }, 2)
    }

    func testStateReauthorizerFailsClosedOnCorruptSymlinkedOrInvalidSchemaState() throws {
        let lib = library!
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(
            libraryID: lib.id,
            stateURL: stateURL
        )

        let invalidPayloads: [String] = [
            #"{}"#,
            #"{"schemaVersion":0,"libraries":[]}"#,
            #"{"schemaVersion":99,"libraries":[]}"#,
            #"{"schemaVersion":true,"libraries":[]}"#,
            #"{"schemaVersion":null,"libraries":[]}"#,
            #"{"schemaVersion":"1","libraries":[]}"#,
            #"{"schemaVersion":2,"libraries":[{"id":"\#(lib.id.uuidString)","displayName":"A","rootPath":"\#(lib.rootPath)","exclusions":[]},{"id":"\#(lib.id.uuidString)","displayName":"B","rootPath":"\#(lib.rootPath)","exclusions":[]}]}"#
        ]

        for payload in invalidPayloads {
            try Data(payload.utf8).write(to: stateURL, options: .atomic)
            XCTAssertThrowsError(try reauthorize(), "Expected failure for payload: \(payload)") { error in
                XCTAssertEqual(error as? MCPWriteError, .libraryUnavailable(libraryID: lib.id))
            }
        }

        // Symlinked state.json must be rejected.
        let realTarget = tempRoot.appendingPathComponent("real-state.json", isDirectory: false)
        try persistLibraries([lib])
        try FileManager.default.moveItem(at: stateURL, to: realTarget)
        try FileManager.default.createSymbolicLink(at: stateURL, withDestinationURL: realTarget)
        XCTAssertThrowsError(try reauthorize()) { error in
            XCTAssertEqual(error as? MCPWriteError, .libraryUnavailable(libraryID: lib.id))
        }

        // Missing state.json must be rejected.
        try FileManager.default.removeItem(at: stateURL)
        XCTAssertThrowsError(try reauthorize()) { error in
            XCTAssertEqual(error as? MCPWriteError, .libraryUnavailable(libraryID: lib.id))
        }
    }

    // MARK: - F47: Committed File Identity Returned Directly Without Post-Save Lookup Race

    func testSaveReturnsCommittedFilesystemIdentityForModifiedAndNoOpSavesAndOmitsFromWireJSON() throws {
        let lib = library!
        let initialBytes = Data("# Plan\n\n## Rollout\nStep 1.\n".utf8)
        let humanBytes = Data("# Plan\n\n## Rollout\nStep 1 (human).\n".utf8)
        let fileURL = try writeBytes(initialBytes, relativePath: "docs/plan.md")
        let initialIdentity = try lstatIdentityAndMtime(at: fileURL).identity
        let initialRevision = DocumentRevisionHasher.sha256Hex(data: initialBytes)

        // 1. No-op human save preserves existing inode and returns it directly.
        let noOpResult = try HumanMarkdownSaveService.save(
            library: lib,
            path: "docs/plan.md",
            expectedRevision: initialRevision,
            data: initialBytes,
            stateURL: stateURL,
            reauthorize: { lib }
        )
        XCTAssertTrue(noOpResult.applied)
        XCTAssertEqual(noOpResult.filesystemIdentity, initialIdentity)

        // 2. Modified human save atomically commits a new inode and returns that exact identity.
        let humanResult = try HumanMarkdownSaveService.save(
            library: lib,
            path: "docs/plan.md",
            expectedRevision: initialRevision,
            data: humanBytes,
            stateURL: stateURL,
            reauthorize: { lib }
        )
        let committedHumanIdentity = try XCTUnwrap(humanResult.filesystemIdentity)
        let onDiskAfterHuman = try lstatIdentityAndMtime(at: fileURL).identity
        XCTAssertEqual(committedHumanIdentity, onDiskAfterHuman)
        XCTAssertNotEqual(committedHumanIdentity, initialIdentity)

        // 3. A subsequent competing save creates a different inode; our prior humanResult still
        //    carries our committed file's identity rather than substituting the competitor's.
        let outline = try MCPReadService.outline(library: lib, path: "docs/plan.md")
        let rolloutID = try XCTUnwrap(outline.sections.first { $0.title == "Rollout" }?.sectionID)

        let previewResult = try MCPWriteService.apply(
            library: lib,
            path: "docs/plan.md",
            expectedRevision: humanResult.revision,
            content: "## Rollout\nStep 1 (agent).\n",
            sectionID: rolloutID,
            preview: true,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )
        XCTAssertNil(previewResult.filesystemIdentity)

        let agentResult = try MCPWriteService.apply(
            library: lib,
            path: "docs/plan.md",
            expectedRevision: humanResult.revision,
            content: "## Rollout\nStep 1 (agent).\n",
            sectionID: rolloutID,
            preview: false,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )
        let committedAgentIdentity = try XCTUnwrap(agentResult.filesystemIdentity)
        let onDiskAfterAgent = try lstatIdentityAndMtime(at: fileURL).identity
        XCTAssertEqual(committedAgentIdentity, onDiskAfterAgent)
        XCTAssertNotEqual(committedHumanIdentity, committedAgentIdentity)

        // 4. Wire JSON encoding of MCPWriteResult must never expose filesystemIdentity / inode metadata.
        let encoded = try JSONEncoder().encode(agentResult)
        let encodedString = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(encodedString.contains("filesystemIdentity"))
        XCTAssertFalse(encodedString.contains("filesystem_identity"))
        XCTAssertFalse(encodedString.contains("systemNumber"))
        XCTAssertFalse(encodedString.contains("fileNumber"))
        let decoded = try JSONDecoder().decode(MCPWriteResult.self, from: encoded)
        XCTAssertNil(decoded.filesystemIdentity)
        XCTAssertEqual(decoded.revision, agentResult.revision)
    }

    // MARK: - F74: Shared Revision & Zero-Copy UTF-8 Validators

    func testSharedRevisionAndUTF8ValidationHelpers() {
        let validRevision = DocumentRevisionHasher.sha256Hex(data: Data("hello".utf8))
        XCTAssertTrue(DocumentRevisionHasher.isValidRevision(validRevision))
        let sectionRevision = ("v1:" + validRevision + ":0").dropFirst(3).dropLast(2)
        XCTAssertTrue(DocumentRevisionHasher.isValidRevision(sectionRevision))
        XCTAssertFalse(DocumentRevisionHasher.isValidRevision(sectionRevision.dropLast()))
        XCTAssertTrue(DocumentRevisionHasher.isValidRevision(DocumentRevisionHasher.emptyContentRevision))

        XCTAssertFalse(DocumentRevisionHasher.isValidRevision(""))
        XCTAssertFalse(DocumentRevisionHasher.isValidRevision(validRevision.uppercased()))
        XCTAssertFalse(DocumentRevisionHasher.isValidRevision(String(validRevision.dropLast())))
        XCTAssertFalse(DocumentRevisionHasher.isValidRevision(validRevision + "a"))
        XCTAssertFalse(DocumentRevisionHasher.isValidRevision(String(validRevision.dropLast()) + "g"))
        XCTAssertFalse(DocumentRevisionHasher.isValidRevision(" " + validRevision))

        XCTAssertTrue(UTF8Validation.isValid(Data()))
        XCTAssertTrue(UTF8Validation.isValid(Data("plain ascii\r\n".utf8)))
        XCTAssertTrue(UTF8Validation.isValid(Data("café 🚀 日本語".utf8)))
        XCTAssertTrue(UTF8Validation.isValid(Data([0xEF, 0xBB, 0xBF]) + Data("BOM text".utf8)))

        XCTAssertFalse(UTF8Validation.isValid(Data([0x80])))
        XCTAssertFalse(UTF8Validation.isValid(Data([0xC3])))
        XCTAssertFalse(UTF8Validation.isValid(Data([0xC0, 0xAF])))
        XCTAssertFalse(UTF8Validation.isValid(Data([0xED, 0xA0, 0x80])))
        XCTAssertFalse(UTF8Validation.isValid(Data([0xFF, 0xFE])))
    }

    // MARK: - F75: Single Canonical Bound Root Identity Matcher

    func testPinnedRootIdentityGuardMatchesBoundRootIdentitySemantics() throws {
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraryRoot)
        let dirFD = Darwin.open(canonicalRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(dirFD, 0)
        defer { if dirFD >= 0 { _ = Darwin.close(dirFD) } }

        let live = try XCTUnwrap(PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: dirFD))

        // Nil bound identity preserves legacy compatibility.
        XCTAssertTrue(PinnedRootIdentityGuard.matchesBoundRootIdentity(nil, liveRootIdentity: live))
        XCTAssertTrue(PinnedRootIdentityGuard.matchesBoundRootIdentity(nil, pinnedRootFD: dirFD))

        // Exact match succeeds.
        XCTAssertTrue(PinnedRootIdentityGuard.matchesBoundRootIdentity(live, liveRootIdentity: live))
        XCTAssertTrue(PinnedRootIdentityGuard.matchesBoundRootIdentity(live, pinnedRootFD: dirFD))

        // Changed inode fails.
        let wrongInode = LibraryRootIdentity(
            systemNumber: live.systemNumber,
            fileNumber: live.fileNumber &+ 1,
            volumeUUID: live.volumeUUID
        )
        XCTAssertFalse(PinnedRootIdentityGuard.matchesBoundRootIdentity(wrongInode, liveRootIdentity: live))
        XCTAssertFalse(PinnedRootIdentityGuard.matchesBoundRootIdentity(wrongInode, pinnedRootFD: dirFD))

        if let volumeUUID = live.volumeUUID {
            // Remounted volume (different st_dev, same inode + volumeUUID) succeeds.
            let remounted = LibraryRootIdentity(
                systemNumber: live.systemNumber &+ 1,
                fileNumber: live.fileNumber,
                volumeUUID: volumeUUID
            )
            XCTAssertTrue(PinnedRootIdentityGuard.matchesBoundRootIdentity(remounted, liveRootIdentity: live))
            XCTAssertTrue(PinnedRootIdentityGuard.matchesBoundRootIdentity(remounted, pinnedRootFD: dirFD))

            // Different volumeUUID fails even with matching (st_dev, st_ino).
            let otherUUID = volumeUUID == "11111111-2222-3333-4444-555555555555"
                ? "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
                : "11111111-2222-3333-4444-555555555555"
            let wrongVolume = LibraryRootIdentity(
                systemNumber: live.systemNumber,
                fileNumber: live.fileNumber,
                volumeUUID: otherUUID
            )
            XCTAssertFalse(PinnedRootIdentityGuard.matchesBoundRootIdentity(wrongVolume, liveRootIdentity: live))
            XCTAssertFalse(PinnedRootIdentityGuard.matchesBoundRootIdentity(wrongVolume, pinnedRootFD: dirFD))
        }
    }

    // MARK: - F91: Neutral PinnedDocumentWriteTransaction Shared by Human & MCP Writers

    func testNeutralWriteTransactionSerializesHumanAndMCPWritesAndPreservesSeparateContracts() throws {
        let lib = library!
        let initialBytes = Data([0xEF, 0xBB, 0xBF]) + Data("# Notes\r\n\r\n## Body\r\nLine 1.\r\n".utf8)
        let humanBytes = Data([0xEF, 0xBB, 0xBF]) + Data("# Notes\r\n\r\n## Body\r\nLine 1 human.\r\n".utf8)
        let mdURL = try writeBytes(initialBytes, relativePath: "notes/shared.md")
        let htmlURL = try writeBytes(Data("<html><body>v1</body></html>\n".utf8), relativePath: "reports/r.html")
        let initialRevision = DocumentRevisionHasher.sha256Hex(data: initialBytes)
        let htmlRevision = DocumentRevisionHasher.sha256Hex(data: Data("<html><body>v1</body></html>\n".utf8))

        // HumanMarkdownSaveService rejects HTML while MCPWriteService rejects full-file Markdown edits.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "reports/r.html",
                expectedRevision: htmlRevision,
                data: Data("<html><body>v2</body></html>\n".utf8),
                stateURL: stateURL,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation for human HTML save, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: htmlURL), Data("<html><body>v1</body></html>\n".utf8))

        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "notes/shared.md",
                expectedRevision: initialRevision,
                content: "# Replaced\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: MCPReadService.sectionRange(in:sectionID:),
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation for MCP full-file Markdown save, got \(error)")
            }
        }

        // Human save preserves BOM + CRLF bytes verbatim through PinnedDocumentWriteTransaction.
        let saveResult = try HumanMarkdownSaveService.save(
            library: lib,
            path: "notes/shared.md",
            expectedRevision: initialRevision,
            data: humanBytes,
            stateURL: stateURL,
            reauthorize: { lib }
        )
        XCTAssertTrue(saveResult.applied)
        XCTAssertEqual(try Data(contentsOf: mdURL), humanBytes)
        XCTAssertEqual(saveResult.filesystemIdentity, try lstatIdentityAndMtime(at: mdURL).identity)
    }
}
