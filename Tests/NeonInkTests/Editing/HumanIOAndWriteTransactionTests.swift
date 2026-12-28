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
        let base = try makeAutoCleaningTempDirectory(prefix: "NeonInkHumanIOAndWriteTxTests")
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

    // MARK: - Helpers

    private func persistLibraries(_ libraries: [LibraryRecord]) throws {
        try PersistenceStore(fileURL: stateURL).save(AppStateSnapshot(libraries: libraries))
    }

    private static func lstatIdentityAndMtime(at url: URL) throws -> (identity: FilesystemIdentity, modifiedAt: Date) {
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
        let fileURL = try writeBytes(originalBytes, to: "notes/plan.md", in: libraryRoot)

        let pastDate = Date(timeIntervalSince1970: 1_700_000_000)
        try setMtime(pastDate, at: fileURL)
        let originalStat = try Self.lstatIdentityAndMtime(at: fileURL)

        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let replacementStatBox = OSAllocatedUnfairLock<(identity: FilesystemIdentity, modifiedAt: Date)?>(initialState: nil)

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
                    let replacement = try? Self.lstatIdentityAndMtime(at: fileURL)
                    replacementStatBox.withLock { $0 = replacement }
                }
                return lib
            }
        )

        let replacementStat = try XCTUnwrap(replacementStatBox.withLock { $0 })
        XCTAssertNotEqual(originalStat.identity, replacementStat.identity)

        // Bytes, revision, inode identity, and mtime must all match the original read descriptor.
        XCTAssertEqual(readResult.data, originalBytes)
        XCTAssertEqual(readResult.revision, DocumentRevisionHasher.sha256Hex(data: originalBytes))
        XCTAssertEqual(readResult.filesystemIdentity, originalStat.identity)
        XCTAssertNotEqual(readResult.filesystemIdentity, replacementStat.identity)

        let returnedMtime = try XCTUnwrap(readResult.modifiedAt)
        XCTAssertEqual(returnedMtime.timeIntervalSince1970, originalStat.modifiedAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNotEqual(returnedMtime.timeIntervalSince1970, replacementStat.modifiedAt.timeIntervalSince1970, accuracy: 1.0)
    }

    // MARK: - F46: Lightweight State Registration Reauthorizer & Fresh In-Lock Checks

    func testStateReauthorizerParsesStateOncePerReadAndSaveWhenUnchanged() throws {
        // A registration read should ignore separate scan history, even if damaged.
        let persistence = PersistenceStore(fileURL: stateURL)
        let heavyLibrary = LibraryRecord(
            id: library.id,
            displayName: library.displayName,
            rootPath: library.rootPath,
            bookmarkData: Data(repeating: 0xAB, count: 4096),
            exclusions: library.exclusions,
            lastDocumentPath: "notes/plan.md",
            rootIdentity: library.rootIdentity
        )
        try persistLibraries([heavyLibrary])
        try Data("broken checkpoint".utf8).write(to: persistence.checkpointURL)

        let initialBytes = Data("# Plan\n\nInitial.\n".utf8)
        let updatedBytes = Data("# Plan\n\nUpdated.\n".utf8)
        _ = try writeBytes(initialBytes, to: "notes/plan.md", in: libraryRoot)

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
        let fileURL = try writeBytes(initialBytes, to: "notes/plan.md", in: libraryRoot)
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

    func testStateReauthorizerRejectsEveryOtherSchemaVersionForARegisteredLibrary() throws {
        let lib = library!
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: lib.id, stateURL: stateURL)
        let registered = try persistedState()
        let current = AppStateSnapshot.currentSchemaVersion
        XCTAssertEqual(registered["schemaVersion"] as? Int, current)

        // Rewriting the untouched state succeeds, so each rejection below comes from the version alone.
        try writeState(registered)
        XCTAssertEqual(try reauthorize().id, lib.id)

        let versions: [(name: String, value: Any?)] = [
            ("missing", nil), ("null", NSNull()), ("true", true), ("text", String(current)),
            ("zero", 0), ("previous", current - 1), ("next", current + 1), ("far future", 99)
        ]
        for version in versions {
            var state = registered
            state["schemaVersion"] = version.value
            try writeState(state)
            XCTAssertThrowsError(try reauthorize(), "Accepted schema version: \(version.name)") { error in
                XCTAssertEqual(error as? MCPWriteError, .libraryUnavailable(libraryID: lib.id), version.name)
            }
        }

        try writeState(registered)
        XCTAssertEqual(try reauthorize().id, lib.id)
    }

    func testStateReauthorizerRejectsDuplicateLibraryRegistrations() throws {
        let lib = library!
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: lib.id, stateURL: stateURL)
        var state = try persistedState()
        let entry = try XCTUnwrap((state["libraries"] as? [[String: Any]])?.first)
        var duplicate = entry
        duplicate["displayName"] = "Duplicate"

        // Two registrations are fine when their IDs differ.
        var other = duplicate
        other["id"] = UUID().uuidString
        state["libraries"] = [entry, other]
        try writeState(state)
        XCTAssertEqual(try reauthorize().id, lib.id)

        state["libraries"] = [entry, duplicate]
        try writeState(state)
        assertLibraryUnavailable(reauthorize)
    }

    func testStateReauthorizerRejectsCorruptState() throws {
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: library.id, stateURL: stateURL)
        let valid = try Data(contentsOf: stateURL)
        XCTAssertNoThrow(try reauthorize())
        for payload in [Data("{}".utf8), Data(), valid.dropLast(valid.count / 2)] {
            try payload.write(to: stateURL, options: .atomic)
            assertLibraryUnavailable(reauthorize)
        }
    }

    func testStateReauthorizerRejectsSymlinkedState() throws {
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: library.id, stateURL: stateURL)
        XCTAssertNoThrow(try reauthorize())
        let realTarget = tempRoot.appendingPathComponent("real-state.json", isDirectory: false)
        try FileManager.default.moveItem(at: stateURL, to: realTarget)
        try FileManager.default.createSymbolicLink(at: stateURL, withDestinationURL: realTarget)
        XCTAssertEqual(try Data(contentsOf: stateURL), try Data(contentsOf: realTarget))
        assertLibraryUnavailable(reauthorize)
    }

    func testStateReauthorizerRejectsMissingState() throws {
        let reauthorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: library.id, stateURL: stateURL)
        XCTAssertNoThrow(try reauthorize())
        try FileManager.default.removeItem(at: stateURL)
        assertLibraryUnavailable(reauthorize)
    }

    private func persistedState() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
    }

    private func writeState(_ state: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL, options: .atomic)
    }

    private func assertLibraryUnavailable(
        _ reauthorize: () throws -> LibraryRecord, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try reauthorize(), file: file, line: line) { error in
            XCTAssertEqual(error as? MCPWriteError, .libraryUnavailable(libraryID: library.id), file: file, line: line)
        }
    }

    // MARK: - F47: Committed File Identity

    func testSaveReturnsCommittedFilesystemIdentityForModifiedAndNoOpSavesAndOmitsFromWireJSON() throws {
        let lib = library!
        let initialBytes = Data("# Plan\n\n## Rollout\nStep 1.\n".utf8)
        let humanBytes = Data("# Plan\n\n## Rollout\nStep 1 (human).\n".utf8)
        let fileURL = try writeBytes(initialBytes, to: "docs/plan.md", in: libraryRoot)
        let initialIdentity = try Self.lstatIdentityAndMtime(at: fileURL).identity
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
        let onDiskAfterHuman = try Self.lstatIdentityAndMtime(at: fileURL).identity
        XCTAssertEqual(committedHumanIdentity, onDiskAfterHuman)
        XCTAssertNotEqual(committedHumanIdentity, initialIdentity)

        // 3. An agent save returns its own identity too, and that identity stays out of its wire JSON.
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
        let onDiskAfterAgent = try Self.lstatIdentityAndMtime(at: fileURL).identity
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

    func testSaveKeepsItsOwnIdentityWhenAnotherAppReplacesTheFileBeforeItReturns() throws {
        let lib = library!
        let original = Data("# Plan\n".utf8)
        let fileURL = try writeBytes(original, to: "docs/plan.md", in: libraryRoot)
        let competitor = tempRoot.appendingPathComponent("competitor.md")
        try Data("# Someone else\n".utf8).write(to: competitor)
        let competitorIdentity = try Self.lstatIdentityAndMtime(at: competitor).identity

        let committed = OSAllocatedUnfairLock<FilesystemIdentity?>(initialState: nil)
        var hooks = DocumentWriteHooks()
        hooks.afterCommit = { _ in
            let live = try? Self.lstatIdentityAndMtime(at: fileURL).identity
            committed.withLock { $0 = live }
            _ = Darwin.rename(competitor.path, fileURL.path)
        }
        let result = try HumanMarkdownSaveService.saveInternal(
            library: lib,
            path: "docs/plan.md",
            expectedRevision: DocumentRevisionHasher.sha256Hex(data: original),
            data: Data("# Plan\n\nMine.\n".utf8),
            stateURL: stateURL,
            limits: .default,
            hooks: hooks,
            reauthorize: { lib }
        )

        let committedIdentity = try XCTUnwrap(committed.withLock { $0 })
        XCTAssertNotEqual(committedIdentity, competitorIdentity)
        XCTAssertEqual(try Self.lstatIdentityAndMtime(at: fileURL).identity, competitorIdentity)
        XCTAssertEqual(result.filesystemIdentity, committedIdentity)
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

    // MARK: - Shared Diff Notes & Created Directory Cleanup

    func testNoteOnlyDiffsKeepTheirCountsAndTruncation() {
        func diff(_ prior: Data, _ new: Data, maxDiffBytes: Int = 4096) -> DocumentWriteDiff {
            DocumentWriteDiffBuilder.buildDiff(
                priorData: prior, newData: new, relativePath: "n.md", format: .markdown, isCreate: false, maxDiffBytes: maxDiffBytes
            )
        }
        func expected(_ text: String, truncated: Bool, prior: Data, new: Data, summary: DocumentChangeSummary? = nil) -> DocumentWriteDiff {
            DocumentWriteDiff(
                unifiedDiff: text, truncated: truncated, addedLines: summary?.addedLines ?? 0, removedLines: summary?.removedLines ?? 0,
                totalHunks: summary?.totalHunks ?? 0, hasChanges: true, priorBytes: prior.count, newBytes: new.count
            )
        }
        let header = "--- a/n.md\n+++ b/n.md\n"

        let lf = Data("a\nb\n".utf8), crlf = Data("a\r\nb\r\n".utf8)
        XCTAssertEqual(diff(lf, crlf), expected(header + "# Only line endings changed\n", truncated: false, prior: lf, new: crlf))
        XCTAssertEqual(diff(lf, crlf, maxDiffBytes: 8), expected("--- a/n.", truncated: true, prior: lf, new: crlf))

        // Different invalid bytes decode to the same replacement character.
        let before = Data([0xFF, 0x0A]), after = Data([0xFE, 0x0A])
        let encoding = header + "# Document metadata or byte encoding changed\n"
        XCTAssertEqual(diff(before, after), expected(encoding, truncated: false, prior: before, new: after))
        XCTAssertEqual(diff(before, after, maxDiffBytes: 8), expected("--- a/n.", truncated: true, prior: before, new: after))

        // The fallback is always marked truncated, even when its whole note fits.
        let long = String(repeating: "x\n", count: DocumentDiffLimits.default.maxLinesPerSide + 1)
        let prior = Data(long.utf8), new = Data((long + "y\n").utf8)
        let engine = DocumentDiffEngine.diff(prior: long, current: long + "y\n")
        XCTAssertTrue(engine.isBoundedFallback)
        let fallback = header + "# Diff preview truncated (document exceeds inline diff budget)\n"
        XCTAssertEqual(diff(prior, new), expected(fallback, truncated: true, prior: prior, new: new, summary: engine.summary))
    }

    func testRejectedCreatedDirectoryIsRemovedWithItsNewParents() throws {
        let rootFD = Darwin.open(libraryRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(rootFD, 0)
        defer { if rootFD >= 0 { _ = Darwin.close(rootFD) } }
        let existing = libraryRoot.appendingPathComponent("Existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)

        // The package check runs after the directory exists, so it must already be recorded for cleanup.
        XCTAssertThrowsError(try DocumentWritePathGuard.walkToParentDirectory(
            rootFD: rootFD, directoryComponents: ["Existing", "New", "Bundle.app"], relativePath: "Existing/New/Bundle.app/Note.md",
            createMissing: true, stopOnMissingForPreview: false
        )) { error in
            XCTAssertEqual(error as? DocumentWriteError, .excludedPath(path: "Existing/New/Bundle.app/Note.md"))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: existing.path), [])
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
}
