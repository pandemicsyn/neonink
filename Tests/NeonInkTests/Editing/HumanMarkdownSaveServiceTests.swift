import Darwin
import Foundation
@testable import NeonInkCore
import NeonInkMCP
import os
import XCTest

final class HumanMarkdownSaveServiceTests: XCTestCase {
    private enum SimulatedError: Error, Equatable {
        case libraryUnregistered
        case diskFailureDuringStaging
        case crashBeforeRename
    }

    private var tempRoot: URL!
    private var libraryRoot: URL!
    private var alternateRoot: URL!
    private var outsideRoot: URL!
    private var stateURL: URL!
    private var library: LibraryRecord!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkHumanSaveTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base

        libraryRoot = base.appendingPathComponent("Library", isDirectory: true)
        alternateRoot = base.appendingPathComponent("AlternateLibrary", isDirectory: true)
        outsideRoot = base.appendingPathComponent("OutsideSecret", isDirectory: true)
        let stateDir = base.appendingPathComponent("AppState", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: alternateRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        stateURL = stateDir.appendingPathComponent("state.json", isDirectory: false)
        library = LibraryRecord(
            id: UUID(),
            displayName: "PersonalNotes",
            rootPath: libraryRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["private", "*.draft.md"]
        )
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    @discardableResult
    private func writeBytes(_ data: Data, relativePath: String, in root: URL? = nil) throws -> URL {
        let base = root ?? libraryRoot!
        let url = base.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    @discardableResult
    private func writeUTF8(_ text: String, relativePath: String, in root: URL? = nil) throws -> URL {
        try writeBytes(Data(text.utf8), relativePath: relativePath, in: root)
    }

    private func sha256(_ data: Data) -> String {
        DocumentRevisionHasher.sha256Hex(data: data)
    }

    private func allEntries(in root: URL) throws -> [String] {
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: root)
        return try FileManager.default.subpathsOfDirectory(atPath: canonical.path).sorted()
    }

    private func statInfo(of url: URL) throws -> (dev: dev_t, ino: UInt64, mode: mode_t) {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return (dev: st.st_dev, ino: UInt64(st.st_ino), mode: st.st_mode & 0o777)
    }

    private func isCaseInsensitiveVolume(for root: URL) -> Bool {
        let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        return DocumentWritePathGuard.isRootCaseInsensitive(rootFD: fd)
    }

    private func markAsPackageDirectory(_ url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isPackage = true
        try mutableURL.setResourceValues(values)
    }

    // MARK: - Public API & Basic Save

    func testNeutralSaveResultRetainsMCPWireContractAndPrivateIdentity() throws {
        let lib = library!
        let original = Data("draft".utf8)
        try writeBytes(original, relativePath: "plan.md")
        let result: DocumentWriteResult = try HumanMarkdownSaveService.save(
            library: lib,
            path: "plan.md",
            expectedRevision: sha256(original),
            data: Data("edited".utf8),
            stateURL: stateURL,
            limits: DocumentWriteLimits(),
            reauthorize: { lib }
        )

        XCTAssertNotNil(result.filesystemIdentity)
        let legacy: MCPWriteResult = result
        let bytes = try JSONEncoder().encode(legacy)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(json.keys), [
            "library_id", "path", "format", "operation", "preview", "applied",
            "previous_revision", "revision", "byte_count", "diff"
        ])
        XCTAssertEqual(json["operation"] as? String, "replace_document")
        let decoded = try JSONDecoder().decode(MCPWriteResult.self, from: bytes)
        XCTAssertNil(decoded.filesystemIdentity)
        XCTAssertEqual(decoded.revision, result.revision)
        XCTAssertEqual(decoded.diff, result.diff)
    }

    func testPublicSixParameterSignatureAndBasicSavePreservesModeAndNeverEnqueuesReview() throws {
        let saveRef: (
            LibraryRecord,
            String,
            String,
            Data,
            URL,
            @Sendable () throws -> LibraryRecord
        ) throws -> MCPWriteResult = HumanMarkdownSaveService.save

        let lib = library!
        let state = stateURL!
        let initial = Data("# Plan\n\nInitial draft.\n".utf8)
        let updated = Data("# Plan\n\nHuman edited draft.\n".utf8)
        let fileURL = try writeBytes(initial, relativePath: "notes/plan.md")
        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o640), 0)

        let initialRev = sha256(initial)
        let updatedRev = sha256(updated)

        let result = try saveRef(
            lib,
            "notes/plan.md",
            initialRev,
            updated,
            state,
            { lib }
        )

        XCTAssertFalse(result.preview)
        XCTAssertTrue(result.applied)
        XCTAssertEqual(result.libraryID, lib.id)
        XCTAssertEqual(result.path, "notes/plan.md")
        XCTAssertEqual(result.format, .markdown)
        XCTAssertEqual(result.operation, .replaceDocument)
        XCTAssertEqual(result.previousRevision, initialRev)
        XCTAssertEqual(result.revision, updatedRev)
        XCTAssertEqual(result.byteCount, updated.count)
        XCTAssertTrue(result.diff.hasChanges)

        XCTAssertEqual(try Data(contentsOf: fileURL), updated)
        XCTAssertEqual(try statInfo(of: fileURL).mode, 0o640)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["notes", "notes/plan.md"])

        // Human saves must never enqueue into MCPReviewQueue.
        let reviewQueue = MCPReviewQueue(stateURL: state)
        XCTAssertTrue(try reviewQueue.pendingRequests().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: reviewQueue.queueDirectoryURL.path))
    }

    // MARK: - Exact UTF-8 Bytes, BOM, Mixed Line Endings & Empty File

    func testExactBOMMixedLineEndingsAndTrailingNewlinePreservedVerbatim() throws {
        let lib = library!
        let state = stateURL!
        let bom = Data([0xEF, 0xBB, 0xBF])

        let initial = bom + Data("# Title\r\nLine LF\nLine CR\rNo trailing newline".utf8)
        let fileURL = try writeBytes(initial, relativePath: "notes/exact.md")
        let rev1 = sha256(initial)

        // 1. Update preserving UTF-8 BOM, mixed CRLF/LF/CR endings, and omitted trailing newline.
        let mixedUpdated = bom + Data("# Title\r\nEdited LF\nKept CR\rStill no trailing newline".utf8)
        let res1 = try HumanMarkdownSaveService.save(
            library: lib,
            path: "notes/exact.md",
            expectedRevision: rev1,
            data: mixedUpdated,
            stateURL: state,
            reauthorize: { lib }
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), mixedUpdated)
        XCTAssertEqual(res1.revision, sha256(mixedUpdated))
        XCTAssertEqual(res1.byteCount, mixedUpdated.count)
        XCTAssertTrue(res1.diff.hasChanges)

        // 2. Explicitly removing the BOM must write exact non-BOM bytes (never re-inject BOM).
        let withoutBOM = Data("# Title\r\nEdited LF\nKept CR\rStill no trailing newline".utf8)
        let res2 = try HumanMarkdownSaveService.save(
            library: lib,
            path: "notes/exact.md",
            expectedRevision: res1.revision,
            data: withoutBOM,
            stateURL: state,
            reauthorize: { lib }
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), withoutBOM)
        XCTAssertNotEqual(res2.revision, res1.revision)
        XCTAssertTrue(res2.diff.hasChanges)

        // 3. Line-ending-only change writes exact bytes and advances revision.
        let lfOnly = Data("# Title\nEdited LF\nKept CR\nStill no trailing newline".utf8)
        let res3 = try HumanMarkdownSaveService.save(
            library: lib,
            path: "notes/exact.md",
            expectedRevision: res2.revision,
            data: lfOnly,
            stateURL: state,
            reauthorize: { lib }
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), lfOnly)
        XCTAssertNotEqual(res3.revision, res2.revision)
        XCTAssertTrue(res3.diff.hasChanges)

        // 4. Clearing a Markdown file to empty valid UTF-8 Data() succeeds cleanly.
        let empty = Data()
        let res4 = try HumanMarkdownSaveService.save(
            library: lib,
            path: "notes/exact.md",
            expectedRevision: res3.revision,
            data: empty,
            stateURL: state,
            reauthorize: { lib }
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), empty)
        XCTAssertEqual(res4.revision, DocumentRevisionHasher.emptyContentRevision)
        XCTAssertEqual(res4.byteCount, 0)
    }

    func testSyncedDescriptorIsClosedOnceEvenWhenInterrupted() throws {
        var calls = 0
        try PinnedDocumentWriteTransaction.closeSyncedFile(42) { fd in
            XCTAssertEqual(fd, 42)
            calls += 1
            errno = calls == 1 ? EINTR : EBADF
            return -1
        }
        XCTAssertEqual(calls, 1)
        XCTAssertThrowsError(try PinnedDocumentWriteTransaction.closeSyncedFile(42) { _ in
            errno = EIO
            return -1
        })
    }

    // MARK: - No-Op Save

    func testNoOpSaveLeavesInodeAndBytesUntouchedWithoutStagingTempFile() throws {
        let lib = library!
        let state = stateURL!
        let original = Data([0xEF, 0xBB, 0xBF]) + Data("# Unchanged\r\nBody.\r\n".utf8)
        let fileURL = try writeBytes(original, relativePath: "notes/noop.md")
        let rev = sha256(original)
        let beforeStat = try statInfo(of: fileURL)

        let staged = OSAllocatedUnfairLock(initialState: false)
        let renamed = OSAllocatedUnfairLock(initialState: false)
        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: { staged.withLock { $0 = true } },
            beforeAtomicRename: { renamed.withLock { $0 = true } }
        )

        let result = try HumanMarkdownSaveService.saveInternal(
            library: lib,
            path: "notes/noop.md",
            expectedRevision: rev,
            data: original,
            stateURL: state,
            limits: .default,
            hooks: hooks,
            reauthorize: { lib }
        )

        XCTAssertTrue(result.applied)
        XCTAssertFalse(result.preview)
        XCTAssertEqual(result.previousRevision, rev)
        XCTAssertEqual(result.revision, rev)
        XCTAssertEqual(result.byteCount, original.count)
        XCTAssertFalse(result.diff.hasChanges)
        XCTAssertEqual(result.diff.unifiedDiff, "")
        XCTAssertFalse(staged.withLock { $0 })
        XCTAssertFalse(renamed.withLock { $0 })

        let afterStat = try statInfo(of: fileURL)
        XCTAssertEqual(afterStat.dev, beforeStat.dev)
        XCTAssertEqual(afterStat.ino, beforeStat.ino)
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["notes", "notes/noop.md"])

        // Even on a no-op save, an external edit before pre-commit revalidation must still conflict.
        let external = Data("# Changed Externally\n".utf8)
        let externalRev = sha256(external)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "notes/noop.md",
                expectedRevision: rev,
                data: original,
                stateURL: state,
                limits: .default,
                hooks: MCPWriteHooks(beforeCommitReauthorize: {
                    try external.write(to: fileURL, options: .atomic)
                }),
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .changedBeforeCommit)
            XCTAssertEqual(conflict.expectedRevision, rev)
            XCTAssertEqual(conflict.currentRevision, externalRev)
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), external)
    }

    // MARK: - Stale Revisions & Agent-vs-Human Serialization

    func testStaleRevisionReturnsTypedConflictAndPreservesNewerFile() throws {
        let lib = library!
        let state = stateURL!
        let v1 = Data("# Notes\n\nVersion 1.\n".utf8)
        let v2 = Data("# Notes\n\nVersion 2 from agent.\n".utf8)
        let v1Rev = sha256(v1)
        let v2Rev = sha256(v2)
        let fileURL = try writeBytes(v2, relativePath: "notes/plan.md")

        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "notes/plan.md",
                expectedRevision: v1Rev,
                data: Data("# Notes\n\nStale human edit.\n".utf8),
                stateURL: state,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.libraryID, lib.id)
            XCTAssertEqual(conflict.path, "notes/plan.md")
            XCTAssertEqual(conflict.reason, .revisionMismatch)
            XCTAssertEqual(conflict.expectedRevision, v1Rev)
            XCTAssertEqual(conflict.currentRevision, v2Rev)
        }

        XCTAssertEqual(try Data(contentsOf: fileURL), v2)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["notes", "notes/plan.md"])
    }

    func testAgentAndHumanSerializeOnExactSameLockAndConflictCleanly() throws {
        let lib = library!
        let state = stateURL!
        let initialText = "# Spec\n\n## Status\nInitial.\n\n## Footer\nUntouched.\n"
        let initialData = Data(initialText.utf8)
        let fileURL = try writeBytes(initialData, relativePath: "shared/spec.md")
        let outline = try MCPReadService.outline(library: lib, path: "shared/spec.md")
        let statusSectionID = try XCTUnwrap(outline.sections.first { $0.title == "Status" }?.sectionID)

        // 1. Agent holds lock -> Human times out on exact same lock -> Agent commits -> Human's stale retry conflicts.
        let agentLocked = DispatchSemaphore(value: 0)
        let releaseAgent = DispatchSemaphore(value: 0)
        let agentDone = DispatchGroup()
        let agentOutcome = OSAllocatedUnfairLock<Result<MCPWriteResult, Error>?>(initialState: nil)

        agentDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<MCPWriteResult, Error>
            do {
                let res = try MCPWriteService.applyInternal(
                    library: lib,
                    path: "shared/spec.md",
                    expectedRevision: outline.revision,
                    content: "## Status\nUpdated by agent.\n\n",
                    sectionID: statusSectionID,
                    preview: false,
                    stateURL: state,
                    limits: .default,
                    hooks: MCPWriteHooks(afterLockAcquired: {
                        agentLocked.signal()
                        releaseAgent.wait()
                    }),
                    resolveSection: MCPReadService.sectionRange(in:sectionID:),
                    reauthorize: { lib }
                )
                outcome = .success(res)
            } catch {
                outcome = .failure(error)
            }
            agentOutcome.withLock { $0 = outcome }
            agentDone.leave()
        }

        var agentReleased = false
        defer {
            if !agentReleased {
                releaseAgent.signal()
            }
            _ = agentDone.wait(timeout: .now() + 5.0)
        }

        XCTAssertEqual(agentLocked.wait(timeout: .now() + 5.0), .success)

        // While agent holds the lock, human save on the same document must block on the exact same lock and time out.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "shared/spec.md",
                expectedRevision: outline.revision,
                data: Data("# Spec\n\n## Status\nHuman edit.\n\n## Footer\nUntouched.\n".utf8),
                stateURL: state,
                limits: MCPWriteLimits(lockTimeoutSeconds: 0.08),
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .lockTimeout(path: "shared/spec.md"))
        }

        releaseAgent.signal()
        agentReleased = true
        XCTAssertEqual(agentDone.wait(timeout: .now() + 5.0), .success)
        let agentResult = try XCTUnwrap(agentOutcome.withLock { $0 }).get()
        XCTAssertTrue(agentResult.applied)

        // Human retrying with the pre-agent revision gets a typed conflict carrying the agent's fresh revision.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "shared/spec.md",
                expectedRevision: outline.revision,
                data: Data("# Spec\n\n## Status\nStale human edit.\n\n## Footer\nUntouched.\n".utf8),
                stateURL: state,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .revisionMismatch)
            XCTAssertEqual(conflict.expectedRevision, outline.revision)
            XCTAssertEqual(conflict.currentRevision, agentResult.revision)
        }

        // 2. Reverse direction: Human holds lock -> Agent times out on exact same lock -> Human commits -> Agent conflicts.
        let outlineAfterAgent = try MCPReadService.outline(library: lib, path: "shared/spec.md")
        let statusAfterAgentID = try XCTUnwrap(outlineAfterAgent.sections.first { $0.title == "Status" }?.sectionID)

        let humanLocked = DispatchSemaphore(value: 0)
        let releaseHuman = DispatchSemaphore(value: 0)
        let humanDone = DispatchGroup()
        let humanOutcome = OSAllocatedUnfairLock<Result<MCPWriteResult, Error>?>(initialState: nil)
        let humanUpdatedData = Data("# Spec\n\n## Status\nHuman took over.\n\n## Footer\nUntouched.\n".utf8)

        humanDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<MCPWriteResult, Error>
            do {
                let res = try HumanMarkdownSaveService.saveInternal(
                    library: lib,
                    path: "shared/spec.md",
                    expectedRevision: outlineAfterAgent.revision,
                    data: humanUpdatedData,
                    stateURL: state,
                    limits: .default,
                    hooks: MCPWriteHooks(afterLockAcquired: {
                        humanLocked.signal()
                        releaseHuman.wait()
                    }),
                    reauthorize: { lib }
                )
                outcome = .success(res)
            } catch {
                outcome = .failure(error)
            }
            humanOutcome.withLock { $0 = outcome }
            humanDone.leave()
        }

        var humanReleased = false
        defer {
            if !humanReleased {
                releaseHuman.signal()
            }
            _ = humanDone.wait(timeout: .now() + 5.0)
        }

        XCTAssertEqual(humanLocked.wait(timeout: .now() + 5.0), .success)

        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "shared/spec.md",
                expectedRevision: outlineAfterAgent.revision,
                content: "## Status\nBlocked agent write.\n\n",
                sectionID: statusAfterAgentID,
                preview: false,
                stateURL: state,
                limits: MCPWriteLimits(lockTimeoutSeconds: 0.08),
                resolveSection: MCPReadService.sectionRange(in:sectionID:),
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .lockTimeout(path: "shared/spec.md"))
        }

        releaseHuman.signal()
        humanReleased = true
        XCTAssertEqual(humanDone.wait(timeout: .now() + 5.0), .success)
        let humanResult = try XCTUnwrap(humanOutcome.withLock { $0 }).get()
        XCTAssertTrue(humanResult.applied)
        XCTAssertEqual(try Data(contentsOf: fileURL), humanUpdatedData)

        // Agent retrying with the stale revision conflicts with Human's fresh revision.
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "shared/spec.md",
                expectedRevision: outlineAfterAgent.revision,
                content: "## Status\nStale agent write.\n\n",
                sectionID: statusAfterAgentID,
                preview: false,
                stateURL: state,
                resolveSection: MCPReadService.sectionRange(in:sectionID:),
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .revisionMismatch)
            XCTAssertEqual(conflict.expectedRevision, outlineAfterAgent.revision)
            XCTAssertEqual(conflict.currentRevision, humanResult.revision)
        }

        // 3. Simultaneous Agent-vs-Human race from same revision yields exactly one winner and one conflict.
        let raceOutline = try MCPReadService.outline(library: lib, path: "shared/spec.md")
        let raceSectionID = try XCTUnwrap(raceOutline.sections.first { $0.title == "Status" }?.sectionID)
        let startGate = DispatchSemaphore(value: 0)
        let readyGroup = DispatchGroup()
        let raceDone = DispatchGroup()
        let raceOutcomes = OSAllocatedUnfairLock<[Result<MCPWriteResult, Error>]>(initialState: [])

        readyGroup.enter()
        raceDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            readyGroup.leave()
            startGate.wait()
            let outcome: Result<MCPWriteResult, Error>
            do {
                let res = try MCPWriteService.apply(
                    library: lib,
                    path: "shared/spec.md",
                    expectedRevision: raceOutline.revision,
                    content: "## Status\nAgent won the race.\n\n",
                    sectionID: raceSectionID,
                    preview: false,
                    stateURL: state,
                    resolveSection: MCPReadService.sectionRange(in:sectionID:),
                    reauthorize: { lib }
                )
                outcome = .success(res)
            } catch {
                outcome = .failure(error)
            }
            raceOutcomes.withLock { $0.append(outcome) }
            raceDone.leave()
        }

        readyGroup.enter()
        raceDone.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            readyGroup.leave()
            startGate.wait()
            let outcome: Result<MCPWriteResult, Error>
            do {
                let res = try HumanMarkdownSaveService.save(
                    library: lib,
                    path: "shared/spec.md",
                    expectedRevision: raceOutline.revision,
                    data: Data("# Spec\n\n## Status\nHuman won the race.\n\n## Footer\nUntouched.\n".utf8),
                    stateURL: state,
                    reauthorize: { lib }
                )
                outcome = .success(res)
            } catch {
                outcome = .failure(error)
            }
            raceOutcomes.withLock { $0.append(outcome) }
            raceDone.leave()
        }

        readyGroup.wait()
        startGate.signal()
        startGate.signal()
        raceDone.wait()

        let collected = raceOutcomes.withLock { $0 }
        XCTAssertEqual(collected.count, 2)
        var winners: [MCPWriteResult] = []
        var conflicts: [MCPWriteConflict] = []
        for item in collected {
            switch item {
            case .success(let res):
                winners.append(res)
            case .failure(let err):
                guard case MCPWriteError.conflict(let conflict) = err else {
                    return XCTFail("Expected conflict, got \(err)")
                }
                conflicts.append(conflict)
            }
        }
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(conflicts.count, 1)

        let winner = try XCTUnwrap(winners.first)
        let loserConflict = try XCTUnwrap(conflicts.first)
        let finalDiskRev = sha256(try Data(contentsOf: fileURL))
        XCTAssertEqual(winner.revision, finalDiskRev)
        XCTAssertEqual(loserConflict.reason, .revisionMismatch)
        XCTAssertEqual(loserConflict.expectedRevision, raceOutline.revision)
        XCTAssertEqual(loserConflict.currentRevision, finalDiskRev)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["shared", "shared/spec.md"])
    }

    // MARK: - Rollback, Interrupted Saves & Pre-Commit External Edits

    func testExternalEditDuringStagingCaughtBeforeCommitAndRollsBackTempFile() throws {
        let lib = library!
        let state = stateURL!
        let rootURL = libraryRoot!
        let initial = Data("# Plan\n\nInitial.\n".utf8)
        let external = Data("# Plan\n\nExternal writer committed during staging.\n".utf8)
        let fileURL = try writeBytes(initial, relativePath: "plan.md")
        let initialRev = sha256(initial)
        let externalRev = sha256(external)
        let sawTempFile = OSAllocatedUnfairLock(initialState: false)

        let hooks = MCPWriteHooks(
            afterTempFileWriteBeforeSync: {
                let entries = try FileManager.default.subpathsOfDirectory(atPath: rootURL.path)
                if entries.contains(where: { $0.hasPrefix(".neonink-tmp-") }) {
                    sawTempFile.withLock { $0 = true }
                }
                try external.write(to: fileURL, options: .atomic)
            }
        )

        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "plan.md",
                expectedRevision: initialRev,
                data: Data("# Plan\n\nStale human draft.\n".utf8),
                stateURL: state,
                limits: .default,
                hooks: hooks,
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

        XCTAssertTrue(sawTempFile.withLock { $0 })
        XCTAssertEqual(try Data(contentsOf: fileURL), external)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["plan.md"])
    }

    func testInterruptedSaveRollsBackTempFilePreservesOriginalAndReleasesLock() throws {
        let lib = library!
        let state = stateURL!
        let original = Data("# Rollback Test\n\nSafe original bytes.\n".utf8)
        let fileURL = try writeBytes(original, relativePath: "notes/rollback.md")
        let rev = sha256(original)

        // 1. Failure after temp write before fsync
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "notes/rollback.md",
                expectedRevision: rev,
                data: Data("# Rollback Test\n\nInterrupted staging.\n".utf8),
                stateURL: state,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    throw SimulatedError.diskFailureDuringStaging
                }),
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .diskFailureDuringStaging)
        }

        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["notes", "notes/rollback.md"])

        // 2. Failure right before atomic rename (after fsync & close)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "notes/rollback.md",
                expectedRevision: rev,
                data: Data("# Rollback Test\n\nInterrupted before rename.\n".utf8),
                stateURL: state,
                limits: .default,
                hooks: MCPWriteHooks(beforeAtomicRename: {
                    throw SimulatedError.crashBeforeRename
                }),
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .crashBeforeRename)
        }

        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["notes", "notes/rollback.md"])

        // 3. Recovery save succeeds immediately (lock was released cleanly).
        let recovered = Data("# Rollback Test\n\nRecovered cleanly.\n".utf8)
        let res = try HumanMarkdownSaveService.save(
            library: lib,
            path: "notes/rollback.md",
            expectedRevision: rev,
            data: recovered,
            stateURL: state,
            reauthorize: { lib }
        )
        XCTAssertTrue(res.applied)
        XCTAssertEqual(try Data(contentsOf: fileURL), recovered)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["notes", "notes/rollback.md"])
    }

    // MARK: - Changed Root, Unregistered Library & Mid-Flight Exclusions

    func testChangedRootUnregisteredLibraryAndMidFlightExclusionBlockCommit() throws {
        let lib = library!
        let altRoot = alternateRoot!
        let state = stateURL!
        let original = Data("# Note\n\nOriginal.\n".utf8)
        let altOriginal = Data("# Alternate\n\nMust stay untouched.\n".utf8)
        let fileURL = try writeBytes(original, relativePath: "drafts/note.md")
        let altFileURL = try writeBytes(altOriginal, relativePath: "drafts/note.md", in: altRoot)
        let rev = sha256(original)

        // 1. Unregistered before entry aborts before touching filesystem or probing existence.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "missing/file.md",
                expectedRevision: rev,
                data: Data("# Probe\n".utf8),
                stateURL: state,
                reauthorize: { throw SimulatedError.libraryUnregistered }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .libraryUnregistered)
        }

        // 2. Caller holds stale rootPath compared to current registered rootPath -> rootIdentityChanged.
        let reconnectedLib = LibraryRecord(
            id: lib.id,
            displayName: lib.displayName,
            rootPath: altRoot.path,
            exclusions: lib.exclusions
        )
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "drafts/note.md",
                expectedRevision: rev,
                data: Data("# Updated\n".utf8),
                stateURL: state,
                reauthorize: { reconnectedLib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: lib.id))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try Data(contentsOf: altFileURL), altOriginal)

        // 3. Root reconnected to alternateRoot during staging -> aborts before rename & cleans temp file.
        let reconnected = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "drafts/note.md",
                expectedRevision: rev,
                data: Data("# Should Abort On Reconnect\n".utf8),
                stateURL: state,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    reconnected.withLock { $0 = true }
                }),
                reauthorize: {
                    reconnected.withLock { $0 } ? reconnectedLib : lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: lib.id))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try Data(contentsOf: altFileURL), altOriginal)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["drafts", "drafts/note.md"])

        // 4. Exclusion added mid-flight before commit -> aborts & cleans temp file.
        let excludedMidFlight = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "drafts/note.md",
                expectedRevision: rev,
                data: Data("# Should Abort On Exclusion\n".utf8),
                stateURL: state,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    excludedMidFlight.withLock { $0 = true }
                }),
                reauthorize: {
                    if excludedMidFlight.withLock({ $0 }) {
                        var updated = lib
                        updated.exclusions.append("drafts")
                        return updated
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: "drafts/note.md"))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["drafts", "drafts/note.md"])

        // 5. Library unregistered during staging -> aborts & cleans temp file.
        let unregisteredMidFlight = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "drafts/note.md",
                expectedRevision: rev,
                data: Data("# Should Abort On Unregister\n".utf8),
                stateURL: state,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    unregisteredMidFlight.withLock { $0 = true }
                }),
                reauthorize: {
                    if unregisteredMidFlight.withLock({ $0 }) {
                        throw SimulatedError.libraryUnregistered
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? SimulatedError, .libraryUnregistered)
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertEqual(try allEntries(in: libraryRoot), ["drafts", "drafts/note.md"])

        // 6. On-disk root directory swapped to a different inode at the same path during staging -> aborts & cleans moved temp.
        let currentRoot = libraryRoot!
        let movedRoot = tempRoot.appendingPathComponent("MovedOriginalLibrary", isDirectory: true)
        let replacementBytes = Data("# Replacement Root File\n".utf8)

        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: lib,
                path: "drafts/note.md",
                expectedRevision: rev,
                data: Data("# Should Abort On Root Swap\n".utf8),
                stateURL: state,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    try FileManager.default.moveItem(at: currentRoot, to: movedRoot)
                    let newDrafts = currentRoot.appendingPathComponent("drafts", isDirectory: true)
                    try FileManager.default.createDirectory(at: newDrafts, withIntermediateDirectories: true)
                    try replacementBytes.write(
                        to: newDrafts.appendingPathComponent("note.md"),
                        options: .atomic
                    )
                }),
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: lib.id))
        }

        XCTAssertEqual(
            try Data(contentsOf: movedRoot.appendingPathComponent("drafts/note.md")),
            original
        )
        XCTAssertEqual(try allEntries(in: movedRoot), ["drafts", "drafts/note.md"])
        XCTAssertEqual(
            try Data(contentsOf: currentRoot.appendingPathComponent("drafts/note.md")),
            replacementBytes
        )
        XCTAssertEqual(try allEntries(in: currentRoot), ["drafts", "drafts/note.md"])
    }

    // MARK: - Invalid Files, Missing Files, Symlinks, Invalid UTF-8 & Invalid SHA

    func testInvalidFilesMissingFilesSymlinksInvalidUTF8AndMalformedSHARejected() throws {
        let lib = library!
        let state = stateURL!

        let existingMD = Data("# Valid\n".utf8)
        let existingMDURL = try writeBytes(existingMD, relativePath: "notes/valid.md")
        let validRev = sha256(existingMD)

        let existingHTML = Data("<html><body>Report</body></html>\n".utf8)
        let existingHTMLURL = try writeBytes(existingHTML, relativePath: "reports/bench.html")
        let htmlRev = sha256(existingHTML)

        let existingTXT = Data("Plain text.\n".utf8)
        let existingTXTURL = try writeBytes(existingTXT, relativePath: "notes/plain.txt")
        let txtRev = sha256(existingTXT)

        let excludedDoc = Data("# Private\n".utf8)
        let excludedURL = try writeBytes(excludedDoc, relativePath: "private/secret.md")
        let excludedRev = sha256(excludedDoc)

        let bundleDoc = Data("# Bundle\n".utf8)
        let bundleURL = try writeBytes(bundleDoc, relativePath: "Archive.bundle/note.md")
        let bundleRev = sha256(bundleDoc)

        let customPkgDoc = Data("# CustomPkg\n".utf8)
        let customPkgURL = try writeBytes(customPkgDoc, relativePath: "CustomPkg/note.md")
        try markAsPackageDirectory(libraryRoot.appendingPathComponent("CustomPkg", isDirectory: true))
        let customPkgRev = sha256(customPkgDoc)

        // Outside target for symlink escape checks
        let outsideMD = Data("# Outside Secret\n".utf8)
        let outsideFileURL = try writeBytes(outsideMD, relativePath: "secret.md", in: outsideRoot)
        let outsideRev = sha256(outsideMD)

        // Symlink leaf inside library
        let leafLinkURL = libraryRoot.appendingPathComponent("notes/link.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: leafLinkURL, withDestinationURL: outsideFileURL)

        // Symlink ancestor directory inside library
        let dirLinkURL = libraryRoot.appendingPathComponent("linked-dir", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: dirLinkURL, withDestinationURL: outsideRoot)

        // Directory with .md extension
        let dirNamedMD = libraryRoot.appendingPathComponent("folder.md", isDirectory: true)
        try FileManager.default.createDirectory(at: dirNamedMD, withIntermediateDirectories: true)

        // 1. Missing file & missing parent directory -> fileNotFound, never creates new files or directories.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "notes/new-file.md",
                expectedRevision: validRev,
                data: Data("# New\n".utf8),
                stateURL: state,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .fileNotFound(path: "notes/new-file.md"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryRoot.appendingPathComponent("notes/new-file.md").path))

        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "nonexistent-dir/new.md",
                expectedRevision: validRev,
                data: Data("# New\n".utf8),
                stateURL: state,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .fileNotFound(path: "nonexistent-dir/new.md"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryRoot.appendingPathComponent("nonexistent-dir").path))

        // 2. HTML document rejected (existing Markdown only).
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "reports/bench.html",
                expectedRevision: htmlRev,
                data: Data("<html><body>Changed</body></html>\n".utf8),
                stateURL: state,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation for HTML, got \(error)")
            }
        }
        XCTAssertEqual(try Data(contentsOf: existingHTMLURL), existingHTML)

        // 3. Non-Markdown/HTML extensions rejected.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "notes/plain.txt",
                expectedRevision: txtRev,
                data: Data("Changed.\n".utf8),
                stateURL: state,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .unsupportedFileType(path: "notes/plain.txt"))
        }
        XCTAssertEqual(try Data(contentsOf: existingTXTURL), existingTXT)

        // 4. Excluded paths, hidden paths, and package descendants rejected.
        for (path, rev) in [
            ("private/secret.md", excludedRev),
            (".hidden.md", validRev),
            ("Archive.bundle/note.md", bundleRev),
            ("CustomPkg/note.md", customPkgRev)
        ] {
            XCTAssertThrowsError(
                try HumanMarkdownSaveService.save(
                    library: lib,
                    path: path,
                    expectedRevision: rev,
                    data: Data("# Blocked\n".utf8),
                    stateURL: state,
                    reauthorize: { lib }
                )
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: path))
            }
        }
        XCTAssertEqual(try Data(contentsOf: excludedURL), excludedDoc)
        XCTAssertEqual(try Data(contentsOf: bundleURL), bundleDoc)
        XCTAssertEqual(try Data(contentsOf: customPkgURL), customPkgDoc)

        // 5. Path traversal and malformed paths rejected.
        for badPath in ["", "../escape.md", "/abs.md", "notes/", "notes\\valid.md", "notes//valid.md"] {
            XCTAssertThrowsError(
                try HumanMarkdownSaveService.save(
                    library: lib,
                    path: badPath,
                    expectedRevision: validRev,
                    data: Data("# Bad\n".utf8),
                    stateURL: state,
                    reauthorize: { lib }
                )
            ) { error in
                guard case MCPWriteError.invalidPath = error else {
                    return XCTFail("Expected invalidPath for '\(badPath)', got \(error)")
                }
            }
        }

        // 6. Symlink leaf & symlink ancestor directory rejected without touching outside target.
        for linkPath in ["notes/link.md", "linked-dir/secret.md"] {
            XCTAssertThrowsError(
                try HumanMarkdownSaveService.save(
                    library: lib,
                    path: linkPath,
                    expectedRevision: outsideRev,
                    data: Data("# Symlink Escape\n".utf8),
                    stateURL: state,
                    reauthorize: { lib }
                )
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .symlinkNotAllowed(path: linkPath))
            }
        }
        XCTAssertEqual(try Data(contentsOf: outsideFileURL), outsideMD)

        // 7. Directory with .md extension rejected as invalidFileType.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "folder.md",
                expectedRevision: validRev,
                data: Data("# Dir\n".utf8),
                stateURL: state,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .invalidFileType(path: "folder.md"))
        }

        // 8. Invalid UTF-8 bytes rejected without mutating file.
        for invalidBytes in [Data([0xFF, 0xFE, 0x00]), Data([0xC0, 0xAF]), Data([0xED, 0xA0, 0x80])] {
            XCTAssertThrowsError(
                try HumanMarkdownSaveService.save(
                    library: lib,
                    path: "notes/valid.md",
                    expectedRevision: validRev,
                    data: invalidBytes,
                    stateURL: state,
                    reauthorize: { lib }
                )
            ) { error in
                guard case MCPWriteError.invalidOperation = error else {
                    return XCTFail("Expected invalidOperation for invalid UTF-8, got \(error)")
                }
            }
        }
        XCTAssertEqual(try Data(contentsOf: existingMDURL), existingMD)

        // 9. Malformed expectedRevision rejected before touching disk.
        let malformedSHAs = [
            "",
            "   ",
            "abc123",
            validRev.uppercased(),
            String(validRev.dropLast()),
            String(repeating: "z", count: 64)
        ]
        for badSHA in malformedSHAs {
            XCTAssertThrowsError(
                try HumanMarkdownSaveService.save(
                    library: lib,
                    path: "notes/valid.md",
                    expectedRevision: badSHA,
                    data: Data("# Valid\n".utf8),
                    stateURL: state,
                    reauthorize: { lib }
                )
            ) { error in
                guard case MCPWriteError.invalidOperation = error else {
                    return XCTFail("Expected invalidOperation for SHA '\(badSHA)', got \(error)")
                }
            }
        }

        // 10. Oversized input rejected with inputTooLarge without mutating file.
        let tinyLimits = MCPWriteLimits(maxInputBytes: 8, maxFileBytes: 1024)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: lib,
                path: "notes/valid.md",
                expectedRevision: validRev,
                data: Data("More than eight bytes.\n".utf8),
                stateURL: state,
                limits: tinyLimits,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .inputTooLarge(actualBytes: 23, limitBytes: 8))
        }
        XCTAssertEqual(try Data(contentsOf: existingMDURL), existingMD)
    }

    // MARK: - Private Libraries Independent of MCP Grants

    func testPrivateAndReadOnlyMCPLibrariesSaveCleanlyWithoutMCPGrantOrReviewEnqueue() async throws {
        let lib = library!
        let state = stateURL!
        let initial = Data("# Journal\n\n## Sunday\nQuiet reading.\n".utf8)
        let fileURL = try writeBytes(initial, relativePath: "journal/sunday.md")
        let initialRev = sha256(initial)

        // Persist library in app state with NO MCP grants (private library).
        let persistence = PersistenceStore(fileURL: state)
        try persistence.save(
            AppStateSnapshot(
                libraries: [lib],
                selectedSidebar: .library(lib.id),
                currentDocument: nil,
                appearance: .default,
                libraryBaselines: [:]
            )
        )

        let accessStore = MCPAccessStore(stateURL: state)
        XCTAssertEqual(try accessStore.accessLevel(for: lib.id), .off)

        // MCP agent is denied access to the private library.
        let mcpHandler = MCPLiveToolHandler(stateURL: state)
        let outline = try MCPReadService.outline(library: lib, path: "journal/sunday.md")
        let sundaySectionID = try XCTUnwrap(outline.sections.first { $0.title == "Sunday" }?.sectionID)

        do {
            _ = try await mcpHandler.updateSection(
                MCPUpdateSectionRequest(
                    libraryID: lib.id,
                    path: "journal/sunday.md",
                    expectedRevision: initialRev,
                    sectionID: sundaySectionID,
                    content: "## Sunday\nAgent denied.\n",
                    preview: false
                )
            )
            XCTFail("Expected MCP write to be denied for private library")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
        }

        // Human save uses app registration recheck (independent of MCP grants) and succeeds.
        let humanEdit1 = Data("# Journal\n\n## Sunday\nQuiet reading and private notes.\n".utf8)
        let reauthorizeRegistered: @Sendable () throws -> LibraryRecord = {
            let store = PersistenceStore(fileURL: state)
            guard case .loaded(let snapshot) = store.loadResult(),
                  let current = snapshot.libraries.first(where: { $0.id == lib.id }) else {
                throw SimulatedError.libraryUnregistered
            }
            return current
        }

        let res1 = try HumanMarkdownSaveService.save(
            library: lib,
            path: "journal/sunday.md",
            expectedRevision: initialRev,
            data: humanEdit1,
            stateURL: state,
            reauthorize: reauthorizeRegistered
        )
        XCTAssertTrue(res1.applied)
        XCTAssertEqual(try Data(contentsOf: fileURL), humanEdit1)
        XCTAssertEqual(try accessStore.accessLevel(for: lib.id), .off)

        // With MCP set to readOnly, MCP write is still blocked (.writeAccessRequired), while human save still works.
        try accessStore.setAccessLevel(.readOnly, for: lib.id)
        XCTAssertEqual(try accessStore.accessLevel(for: lib.id), .readOnly)

        do {
            _ = try await mcpHandler.updateSection(
                MCPUpdateSectionRequest(
                    libraryID: lib.id,
                    path: "journal/sunday.md",
                    expectedRevision: res1.revision,
                    sectionID: sundaySectionID,
                    content: "## Sunday\nAgent read-only denied.\n",
                    preview: false
                )
            )
            XCTFail("Expected MCP write to require readWrite grant")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .writeAccessRequired)
        }

        let humanEdit2 = Data("# Journal\n\n## Sunday\nHuman still saves while MCP is read-only.\n".utf8)
        let res2 = try HumanMarkdownSaveService.save(
            library: lib,
            path: "journal/sunday.md",
            expectedRevision: res1.revision,
            data: humanEdit2,
            stateURL: state,
            reauthorize: reauthorizeRegistered
        )
        XCTAssertTrue(res2.applied)
        XCTAssertEqual(try Data(contentsOf: fileURL), humanEdit2)

        // Neither human save ever enqueues into MCPReviewQueue.
        let queue = MCPReviewQueue(stateURL: state)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.queueDirectoryURL.path))
    }

    // MARK: - Canonical Filename Preservation (Case & Unicode Normalization)

    func testCanonicalFilenamePreservedForCaseAndUnicodeVariants() throws {
        let lib = library!
        let state = stateURL!
        let caseInsensitive = isCaseInsensitiveVolume(for: libraryRoot)

        let migrationInitial = Data("# Migration\n\nInitial.\n".utf8)
        let migrationURL = try writeBytes(migrationInitial, relativePath: "Plans/Migration.md")
        let migrationRev = sha256(migrationInitial)

        let cafeInitial = Data("# Cafe\n\nEspresso.\n".utf8)
        let cafeNFDPath = "Plans/Cafe\u{0301}.md"
        let cafeNFCPath = "Plans/Caf\u{00E9}.md"
        _ = try writeBytes(cafeInitial, relativePath: cafeNFDPath)
        let cafeRev = sha256(cafeInitial)

        let plansDir = libraryRoot.appendingPathComponent("Plans", isDirectory: true)
        let originalCafeEntry = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(atPath: plansDir.path)
                .first { $0.precomposedStringWithCanonicalMapping == "Caf\u{00E9}.md" }
        )

        // 1. Case-variant save on case-insensitive APFS preserves canonical on-disk casing.
        let migrationPathToSave = caseInsensitive ? "plans/migration.md" : "Plans/Migration.md"
        let migrationUpdated = Data("# Migration\n\nUpdated preserving case.\n".utf8)
        let migrationResult = try HumanMarkdownSaveService.save(
            library: lib,
            path: migrationPathToSave,
            expectedRevision: migrationRev,
            data: migrationUpdated,
            stateURL: state,
            reauthorize: { lib }
        )

        XCTAssertEqual(migrationResult.path, "Plans/Migration.md")
        XCTAssertEqual(try Data(contentsOf: migrationURL), migrationUpdated)

        let entriesAfterMigration = try FileManager.default.contentsOfDirectory(atPath: plansDir.path)
        XCTAssertTrue(entriesAfterMigration.contains("Migration.md"))
        XCTAssertFalse(entriesAfterMigration.contains("migration.md"))

        // 2. Unicode NFC/NFD variant save preserves exact on-disk filename bytes and returns canonical NFC path.
        let cafeLookupPath = caseInsensitive ? "plans/caf\u{00E9}.md" : cafeNFDPath
        let cafeUpdated = Data("# Cafe\n\nCortado.\n".utf8)
        let cafeResult = try HumanMarkdownSaveService.save(
            library: lib,
            path: cafeLookupPath,
            expectedRevision: cafeRev,
            data: cafeUpdated,
            stateURL: state,
            reauthorize: { lib }
        )

        XCTAssertEqual(Array(cafeResult.path.utf8), Array(cafeNFCPath.utf8))
        let entriesAfterCafe = try FileManager.default.contentsOfDirectory(atPath: plansDir.path)
        let preservedCafeEntry = try XCTUnwrap(
            entriesAfterCafe.first { $0.precomposedStringWithCanonicalMapping == "Caf\u{00E9}.md" }
        )
        XCTAssertEqual(Array(preservedCafeEntry.utf8), Array(originalCafeEntry.utf8))
        XCTAssertEqual(
            try Data(contentsOf: plansDir.appendingPathComponent(preservedCafeEntry)),
            cafeUpdated
        )
    }

    // MARK: - Existing MCP Contract Stays Unchanged

    func testExistingMCPContractUnchangedFullFileMarkdownReplacementRemainsForbidden() throws {
        // Verify exact 8-parameter MCPWriteService.apply public signature is untouched.
        let mcpApplyRef: (
            LibraryRecord,
            String,
            String?,
            String,
            String?,
            Bool,
            @Sendable (Data, String) throws -> Range<Int>,
            @Sendable () throws -> LibraryRecord
        ) throws -> MCPWriteResult = MCPWriteService.apply
        _ = mcpApplyRef

        let lib = library!
        let state = stateURL!
        let initialMD = "# Plan\n\n## Rollout\nStep 1.\n"
        let mdURL = try writeUTF8(initialMD, relativePath: "docs/plan.md")
        let mdRev = sha256(Data(initialMD.utf8))

        // Full-file Markdown replacement via MCPWriteService MUST still be rejected in both preview and commit modes.
        for preview in [true, false] {
            XCTAssertThrowsError(
                try MCPWriteService.apply(
                    library: lib,
                    path: "docs/plan.md",
                    expectedRevision: mdRev,
                    content: "# Replaced\n",
                    sectionID: nil,
                    preview: preview,
                    stateURL: state,
                    resolveSection: MCPReadService.sectionRange(in:sectionID:),
                    reauthorize: { lib }
                )
            ) { error in
                guard case MCPWriteError.invalidOperation = error else {
                    return XCTFail("Expected invalidOperation for MCP full-file Markdown replacement, got \(error)")
                }
            }
        }
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), initialMD)

        // MCP section replacement on Markdown and complete replacement on HTML still work identically.
        let outline = try MCPReadService.outline(library: lib, path: "docs/plan.md")
        let rolloutID = try XCTUnwrap(outline.sections.first { $0.title == "Rollout" }?.sectionID)
        let sectionResult = try MCPWriteService.apply(
            library: lib,
            path: "docs/plan.md",
            expectedRevision: outline.revision,
            content: "## Rollout\nStep 1 and Step 2.\n",
            sectionID: rolloutID,
            preview: false,
            stateURL: state,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )
        XCTAssertTrue(sectionResult.applied)
        XCTAssertEqual(sectionResult.operation, .replaceSection)
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "# Plan\n\n## Rollout\nStep 1 and Step 2.\n")

        let initialHTML = "<html><body><h1>v1</h1></body></html>\n"
        let htmlURL = try writeUTF8(initialHTML, relativePath: "docs/report.html")
        let htmlRev = sha256(Data(initialHTML.utf8))
        let htmlResult = try MCPWriteService.apply(
            library: lib,
            path: "docs/report.html",
            expectedRevision: htmlRev,
            content: "<html><body><h1>v2</h1></body></html>\n",
            sectionID: nil,
            preview: false,
            stateURL: state,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )
        XCTAssertTrue(htmlResult.applied)
        XCTAssertEqual(htmlResult.operation, .replaceDocument)
        XCTAssertEqual(try String(contentsOf: htmlURL, encoding: .utf8), "<html><body><h1>v2</h1></body></html>\n")
    }
}
