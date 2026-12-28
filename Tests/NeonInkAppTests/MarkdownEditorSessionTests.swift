import Darwin
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkKit
import os
import XCTest

@MainActor
final class MarkdownEditorSessionTests: XCTestCase {
    // MARK: - Scratch Workspace Helpers

    private func makeScratchWorkspace(prefix: String = "MarkdownEditorSessionTests") throws -> EditorScratchWorkspace {
        try makeEditorScratchWorkspace(prefix: prefix, libraryName: "Scratch Notes")
    }

    @discardableResult
    private func writeUTF8(
        _ text: String,
        to relativePath: String,
        in workspace: EditorScratchWorkspace
    ) throws -> URL {
        try writeData(Data(text.utf8), to: relativePath, in: workspace.libraryURL)
    }

    // MARK: - 1. Unchanged Open / Close Leaves Bytes & Drafts Untouched

    func testUnchangedOpenAndCloseLeavesExactBytesUntouchedAndWritesNoDraft() async throws {
        let workspace = try makeScratchWorkspace()
        var originalBytes = Data(SourceTextCodec.utf8BOM)
        originalBytes.append(Data("# Mixed Endings\r\nLine two\nLine three\rFinal line without newline".utf8))
        let fileURL = try writeData(originalBytes, to: "notes/mixed.md", in: workspace.libraryURL)
        let originalRevision = DocumentRevisionHasher.sha256Hex(data: originalBytes)
        let originalAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let originalModDate = originalAttrs[.modificationDate] as? Date
        let originalInode = (originalAttrs[.systemFileNumber] as? NSNumber)?.uint64Value

        let loaded = try loadDocument(relativePath: "notes/mixed.md", in: workspace)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)

        let openResult = await session.open(document: loaded, in: workspace.library)
        XCTAssertEqual(
            openResult,
            .opened(documentID: loaded.id, revision: originalRevision, hasRecoverableDraft: false)
        )
        XCTAssertTrue(session.isOpen)
        XCTAssertEqual(session.documentID, loaded.id)
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual(session.saveState, .clean)
        XCTAssertEqual(session.paneState.lineEndingDisplayLabel, "BOM · Mixed")
        XCTAssertFalse(session.paneState.canSave)

        // Moving selection without editing must not dirty or create a draft.
        session.updateSelection(EditorSelection(location: 4, length: 5))
        XCTAssertFalse(session.hasUnsavedChanges)

        // Standard save on clean buffer is a no-op.
        let saveOutcome = await session.save()
        XCTAssertEqual(saveOutcome, .noChanges)

        let closedCleanly = await session.close()
        XCTAssertTrue(closedCleanly)
        XCTAssertFalse(session.isOpen)
        XCTAssertNil(session.documentID)

        let afterBytes = try Data(contentsOf: fileURL)
        let afterAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual(afterBytes, originalBytes)
        XCTAssertEqual(afterAttrs[.modificationDate] as? Date, originalModDate)
        XCTAssertEqual((afterAttrs[.systemFileNumber] as? NSNumber)?.uint64Value, originalInode)

        let savedDrafts = await workspace.draftStore.listDrafts()
        XCTAssertTrue(savedDrafts.isEmpty)
        await assertDraftMissing(loaded.id, in: workspace.draftStore)
    }

    // MARK: - 2. Exact Byte Preservation (BOM + Mixed Endings), Private Library & No MCP Inbox

    func testSavePreservesMixedLineEndingsAndBOMWithoutMCPGrantOrInboxEntry() async throws {
        let workspace = try makeScratchWorkspace()
        var originalBytes = Data(SourceTextCodec.utf8BOM)
        originalBytes.append(Data("# Plan\r\nAlpha line\nBeta line\rGamma line".utf8))
        let fileURL = try writeData(originalBytes, to: "plan.md", in: workspace.libraryURL)

        let loaded = try loadDocument(relativePath: "plan.md", in: workspace)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)

        var completions: [MarkdownEditorSaveCompletion] = []
        session.onSaveCompleted = { completions.append($0) }

        let openResult = await session.open(document: loaded, in: workspace.library)
        guard case .opened = openResult else {
            return XCTFail("Expected open to succeed, got \(openResult)")
        }

        // Edit only line 2 ("Alpha line" -> "Alpha revised") via the editor update path.
        session.updateText("# Plan\nAlpha revised\nBeta line\nGamma line")
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertEqual(session.saveState, .dirty)
        XCTAssertTrue(session.paneState.isStandardSaveEnabled)

        let outcome = await session.save()
        guard case .saved(let writeResult) = outcome else {
            return XCTFail("Expected save to succeed on private library, got \(outcome)")
        }
        XCTAssertTrue(writeResult.applied)
        XCTAssertFalse(session.hasUnsavedChanges)
        if case .saved = session.saveState {
        } else {
            XCTFail("Expected .saved state, got \(session.saveState)")
        }

        var expectedBytes = Data(SourceTextCodec.utf8BOM)
        expectedBytes.append(Data("# Plan\r\nAlpha revised\nBeta line\rGamma line".utf8))
        let diskBytes = try Data(contentsOf: fileURL)
        XCTAssertEqual(diskBytes, expectedBytes)
        XCTAssertEqual(writeResult.revision, DocumentRevisionHasher.sha256Hex(data: expectedBytes))

        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(completions.first?.documentID, loaded.id)
        XCTAssertEqual(completions.first?.hasRemainingUnsavedChanges, false)

        // Draft cleaned up after committed save.
        _ = await session.flushDraft()
        await assertDraftMissing(loaded.id, in: workspace.draftStore)

        // Human saves must not require an MCP grant or enqueue automatic MCP Inbox entries.
        let accessStore = MCPAccessStore(stateURL: workspace.stateURL)
        let accessLevel = try accessStore.accessLevel(for: workspace.library.id)
        XCTAssertEqual(accessLevel, .off)
        let reviewQueue = MCPReviewQueue(stateURL: workspace.stateURL)
        let pendingRequests = try reviewQueue.pendingRequests(forLibraryID: nil)
        XCTAssertTrue(pendingRequests.isEmpty)
    }

    // MARK: - 3. Input Validation Rejects HTML, Truncated, Fallback, Invalid UTF-8 & Symlinks

    func testRejectsHTMLTruncatedInvalidUTF8SymlinkAndLibraryMismatchWithoutCrashing() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("<html><body><h1>Benchmark</h1></body></html>", to: "report.html", in: workspace)
        _ = try writeUTF8("# Valid\nBody\n", to: "valid.md", in: workspace)
        _ = try writeData(Data([0xFF, 0xFE, 0x00, 0x80]), to: "corrupt.md", in: workspace.libraryURL)

        let outsideURL = workspace.rootURL.appendingPathComponent("outside.md", isDirectory: false)
        try Data("# Outside\n".utf8).write(to: outsideURL, options: .atomic)
        let symlinkURL = workspace.libraryURL.appendingPathComponent("linked.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideURL)

        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)

        // HTML document must be rejected.
        let htmlDoc = try loadDocument(relativePath: "report.html", in: workspace)
        let htmlResult = await session.open(document: htmlDoc, in: workspace.library)
        XCTAssertEqual(htmlResult, .rejected(.unsupportedFormat(.html)))
        XCTAssertFalse(session.isOpen)

        // Truncated excerpt must be rejected.
        let validDoc = try loadDocument(relativePath: "valid.md", in: workspace)
        let truncatedDoc = LoadedDocument(
            id: validDoc.id,
            fileURL: validDoc.fileURL,
            format: .markdown,
            fileSizeBytes: 5 * 1024 * 1024,
            contentRevision: validDoc.contentRevision,
            sourceText: validDoc.sourceText,
            isTruncatedExcerpt: true,
            parsedDocument: nil,
            outline: [],
            fallbackReason: .fileTooLarge(actualBytes: 5 * 1024 * 1024, limitBytes: DocumentLoader.defaultMaxRenderBytes),
            parseDiagnostics: []
        )
        let truncatedResult = await session.open(document: truncatedDoc, in: workspace.library)
        XCTAssertEqual(truncatedResult, .rejected(.truncatedExcerpt))
        XCTAssertFalse(session.isOpen)

        // Invalid UTF-8 loaded document must be rejected.
        let corruptDoc = try loadDocument(relativePath: "corrupt.md", in: workspace)
        let corruptResult = await session.open(document: corruptDoc, in: workspace.library)
        XCTAssertEqual(corruptResult, .rejected(.documentFallback(.invalidUTF8)))
        XCTAssertFalse(session.isOpen)

        // Even if a forged LoadedDocument claims valid Markdown, disk read rejects symlink & invalid UTF-8.
        let forgedSymlinkDoc = LoadedDocument(
            id: DocumentID(libraryID: workspace.library.id, relativePath: "linked.md"),
            fileURL: symlinkURL,
            format: .markdown,
            fileSizeBytes: 10,
            sourceText: "# Outside\n",
            isTruncatedExcerpt: false,
            parsedDocument: nil,
            outline: [],
            fallbackReason: nil,
            parseDiagnostics: []
        )
        let symlinkResult = await session.open(document: forgedSymlinkDoc, in: workspace.library)
        XCTAssertEqual(symlinkResult, .rejected(.symlinkOrNonRegularFile))
        XCTAssertFalse(session.isOpen)

        // Library mismatch must be rejected.
        let otherLibrary = LibraryRecord(displayName: "Other", rootPath: workspace.libraryURL.path)
        let mismatchResult = await session.open(document: validDoc, in: otherLibrary)
        XCTAssertEqual(mismatchResult, .rejected(.libraryMismatch))
        XCTAssertFalse(session.isOpen)

        // The file can become invalid after a valid load.
        try writeData(Data([0xFF]), to: "valid.md", in: workspace.libraryURL)
        let staleResult = await session.open(document: validDoc, in: workspace.library)
        XCTAssertEqual(staleResult, .rejected(.invalidUTF8))
        XCTAssertFalse(session.isOpen)
    }

    // MARK: - 4. Draft Recovery & Relaunch (Flush Before Debounce + Reopen Preservation)

    func testDraftFlushOnQuitAndRecoveryAcrossRelaunchPreservesSelectionAndText() async throws {
        let workspace = try makeScratchWorkspace()
        let fileURL = try writeUTF8("# Roadmap\n\nOriginal paragraph.\n", to: "roadmap.md", in: workspace)
        let loaded = try loadDocument(relativePath: "roadmap.md", in: workspace)

        // Use a long debounce (10s) to prove quit/close guarantees an immediate flush.
        let session1 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session1.open(document: loaded, in: workspace.library)
        session1.updateText("# Roadmap\n\nRecovered draft paragraph.\n")
        session1.updateSelection(EditorSelection(location: 11, length: 9))
        XCTAssertTrue(session1.needsFlushBeforeQuit)

        let quitFlushed = await session1.prepareForQuit()
        XCTAssertTrue(quitFlushed)
        let initialDraft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(initialDraft?.selection, session1.selection)
        session1.updateSelection(EditorSelection(location: 2, length: 0))
        session1.updateSelection(EditorSelection(location: 3, length: 0))
        XCTAssertFalse(session1.needsFlushBeforeQuit)
        _ = await session1.close()
        let afterCaretMove = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(afterCaretMove?.version, initialDraft?.version)

        // File on disk must still contain the original bytes.
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "# Roadmap\n\nOriginal paragraph.\n")

        // Simulate app relaunch with brand new EditorDraftStore and MarkdownEditorSession.
        let relaunchedDraftStore = EditorDraftStore(stateURL: workspace.stateURL)
        let session2 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: relaunchedDraftStore
        )

        let reopenResult = await session2.open(document: loaded, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = reopenResult else {
            return XCTFail("Expected open to succeed on relaunch, got \(reopenResult)")
        }
        XCTAssertTrue(hasRecoverable)
        XCTAssertTrue(session2.hasRecoverableDraft)
        XCTAssertEqual(session2.text, "# Roadmap\n\nOriginal paragraph.\n")

        // Closing without clicking Recover or Discard must NOT delete the draft.
        _ = await session2.close()
        let stillPersisted = await relaunchedDraftStore.loadDraft(for: loaded.id)
        XCTAssertNotNil(stillPersisted)

        // Reopen again and explicitly recover the draft.
        _ = await session2.open(document: loaded, in: workspace.library)
        let recoverOutcome = await session2.recoverDraft()
        XCTAssertEqual(recoverOutcome, .recovered(hasConflict: false))
        XCTAssertEqual(session2.text, "# Roadmap\n\nRecovered draft paragraph.\n")
        XCTAssertEqual(session2.selection.location, 11)
        XCTAssertEqual(session2.selection.length, 9)
        XCTAssertEqual(session2.saveState, .dirty)
        XCTAssertFalse(session2.hasRecoverableDraft)

        // Commit recovered draft to disk.
        let saveOutcome = await session2.save()
        guard case .saved = saveOutcome else {
            return XCTFail("Expected save after recovery to succeed, got \(saveOutcome)")
        }
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "# Roadmap\n\nRecovered draft paragraph.\n")
    }

    // MARK: - 5. Another Agent Write During Edit -> Conflict, Third-Edit Detection & Resolution

    func testAnotherAgentWritePreservesBothVersionsAndSaveAfterReviewDetectsThirdEdit() async throws {
        let workspace = try makeScratchWorkspace()
        let initialText = "# Migration\n\n## Rollout\n\nInitial step.\n"
        let fileURL = try writeUTF8(initialText, to: "migration.md", in: workspace)
        let initialRevision = DocumentRevisionHasher.sha256Hex(data: Data(initialText.utf8))
        let loaded = try loadDocument(relativePath: "migration.md", in: workspace)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        _ = await session.open(document: loaded, in: workspace.library)

        // Human edits locally.
        session.updateText("# Migration\n\n## Rollout\n\nHuman edited rollout notes.\n")
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)

        // An agent writes a new revision using MCPWriteService (revision B).
        let agentWriteResult = try MCPWriteService.apply(
            library: workspace.library,
            path: "migration.md",
            expectedRevision: initialRevision,
            content: "## Rollout\n\nAgent added rollback checklist.\n",
            sectionID: "rollout",
            preview: false,
            stateURL: workspace.stateURL,
            resolveSection: { rawData, sectionID in
                guard let headingRange = rawData.range(of: Data("## Rollout".utf8)) else {
                    throw MCPWriteError.invalidSectionRange(sectionID: sectionID)
                }
                return headingRange.lowerBound..<rawData.count
            },
            reauthorize: { workspace.library }
        )
        let agentRevB = agentWriteResult.revision

        // External change notification transitions dirty editor into side-by-side conflict.
        let refreshOutcome = await session.handleExternalChange(for: loaded.id, currentRevision: agentRevB)
        XCTAssertEqual(refreshOutcome, .conflictDetected(diskRevision: agentRevB))
        XCTAssertEqual(session.saveState, .conflict)
        XCTAssertTrue(session.hasActiveConflict)
        XCTAssertEqual(session.comparedDiskRevision, agentRevB)
        XCTAssertEqual(session.text, "# Migration\n\n## Rollout\n\nHuman edited rollout notes.\n")
        XCTAssertEqual(session.conflict?.diskText, "# Migration\n\n## Rollout\n\nAgent added rollback checklist.\n")
        XCTAssertEqual(
            session.conflict?.reason,
            "The saved file changed while you were editing. Compare it with your changes before saving."
        )
        XCTAssertFalse(session.paneState.isStandardSaveEnabled)

        // Ordinary save refuses to overwrite an active conflict.
        let blockedSave = await session.save()
        XCTAssertEqual(blockedSave, .unavailable)

        // Human merges both edits into their draft.
        let mergedText = "# Migration\n\n## Rollout\n\nHuman edited rollout notes.\nAgent added rollback checklist.\n"
        session.updateText(mergedText)

        // Before the human clicks "Save Changes to File", a THIRD edit lands on disk (revision C).
        let thirdEditText = "# Migration\n\n## Rollout\n\nThird external edit from another agent.\n"
        _ = try writeUTF8(thirdEditText, to: "migration.md", in: workspace)
        let thirdRevC = DocumentRevisionHasher.sha256Hex(data: Data(thirdEditText.utf8))

        // Explicit save-after-review passes agentRevB and MUST detect the third edit instead of overwriting it!
        let thirdEditConflict = await session.saveAfterConflictReview()
        XCTAssertEqual(thirdEditConflict, .conflict(currentDiskRevision: thirdRevC))
        XCTAssertEqual(session.saveState, .conflict)
        XCTAssertEqual(session.comparedDiskRevision, thirdRevC)
        XCTAssertEqual(session.conflict?.diskText, thirdEditText)
        XCTAssertEqual(
            session.conflict?.reason,
            "The saved file changed again before we could save. Compare the latest version with your changes before saving."
        )
        XCTAssertEqual(
            session.statusMessage,
            "The saved file changed again before we could save. Compare the latest version with your changes before saving."
        )
        XCTAssertEqual(session.text, mergedText)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), thirdEditText)

        // After reviewing revision C, explicit save-after-review uses thirdRevC and succeeds.
        let finalMerged = "# Migration\n\n## Rollout\n\nHuman + Agent + Third edit reconciled.\n"
        session.updateText(finalMerged)
        let finalSave = await session.saveAfterConflictReview()
        guard case .saved(let finalResult) = finalSave else {
            return XCTFail("Expected saveAfterConflictReview against rev C to succeed, got \(finalSave)")
        }
        XCTAssertEqual(finalResult.previousRevision, thirdRevC)
        XCTAssertFalse(session.hasActiveConflict)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), finalMerged)
    }

    // MARK: - 6. Failed Conflicting Save Preserves Draft & Fails Visibly

    func testFailedConflictingSaveAndRevokedLibraryReauthorizationPreserveDraft() async throws {
        let workspace = try makeScratchWorkspace()
        let fileURL = try writeUTF8("# Spec\n\nVersion 1.\n", to: "spec.md", in: workspace)
        let loaded = try loadDocument(relativePath: "spec.md", in: workspace)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        _ = await session.open(document: loaded, in: workspace.library)
        session.updateText("# Spec\n\nUnsaved human revision.\n")

        // External write creates a conflict before human clicks Save (without prior FSEvents refresh).
        _ = try writeUTF8("# Spec\n\nAgent version on disk.\n", to: "spec.md", in: workspace)
        let diskRev = DocumentRevisionHasher.sha256Hex(data: Data("# Spec\n\nAgent version on disk.\n".utf8))

        let conflictOutcome = await session.save()
        XCTAssertEqual(conflictOutcome, .conflict(currentDiskRevision: diskRev))
        XCTAssertEqual(session.saveState, .conflict)
        XCTAssertEqual(session.text, "# Spec\n\nUnsaved human revision.\n")
        XCTAssertEqual(session.conflict?.diskText, "# Spec\n\nAgent version on disk.\n")

        // Now remove the library from persisted state.json so reauthorization fails during conflict save.
        try workspace.persistence.save(AppStateSnapshot(libraries: []))

        let failedSave = await session.saveAfterConflictReview()
        guard case .failed(let message) = failedSave else {
            return XCTFail("Expected reauthorization failure, got \(failedSave)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertEqual(session.saveState, .failed(message))
        XCTAssertTrue(session.hasActiveConflict)
        XCTAssertEqual(session.text, "# Spec\n\nUnsaved human revision.\n")

        // On-disk file untouched and draft preserved durably in EditorDraftStore.
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "# Spec\n\nAgent version on disk.\n")
        _ = await session.flushDraft()
        let persistedDraft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(persistedDraft?.editedText, "# Spec\n\nUnsaved human revision.\n")
    }

    func testReviewedSaveKeepsARecoveryCopyBeforeWritingTheFile() async throws {
        let workspace = try makeScratchWorkspace()
        let fileURL = try writeUTF8("Original", to: "spec.md", in: workspace)
        let loaded = try loadDocument(relativePath: "spec.md", in: workspace)
        let saves = OSAllocatedUnfairLock(initialState: 0)
        let entered = XCTestExpectation(description: "The reviewed save started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000,
            saveAction: { library, path, expectedRevision, data, stateURL, reauthorize in
                let count = saves.withLock { $0 += 1; return $0 }
                if count == 2 {
                    entered.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 60), .success, "The test never released the save.")
                    throw MCPWriteError.ioFailure(operation: "rename", errno: EIO)
                }
                return try HumanMarkdownSaveService.save(
                    library: library, path: path, expectedRevision: expectedRevision, data: data,
                    stateURL: stateURL, reauthorize: reauthorize
                )
            }
        )
        _ = await session.open(document: loaded, in: workspace.library)
        session.updateText("Mine")
        try writeUTF8("Theirs", to: "spec.md", in: workspace)
        guard case .conflict = await session.save() else { return XCTFail("Expected a conflict before the review") }

        session.updateText("Merged")
        let reviewed = Task { await session.saveAfterConflictReview() }
        guard await waitForSaveEntry(entered) else {
            reviewed.cancel()
            return
        }
        let recovery = await EditorDraftStore(stateURL: workspace.stateURL).loadDraft(for: loaded.id)
        XCTAssertEqual(recovery?.editedText, "Merged")
        release.signal()
        guard case .failed = await reviewed.value else { return XCTFail("Expected the reviewed save to fail") }
        XCTAssertEqual(session.text, "Merged")
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "Theirs")
    }

    // MARK: - 7. Real User Changes During Asynchronous Saving

    func testAutosaveDrainsTypingDuringWriteAndPreservesEncodingOnClose() async throws {
        let workspace = try makeScratchWorkspace()
        let original = Data(SourceTextCodec.utf8BOM) + Data("First\r\n".utf8)
        let url = try writeData(original, to: "Field.md", in: workspace.libraryURL)
        let loaded = try loadDocument(relativePath: "Field.md", in: workspace)
        let entered = XCTestExpectation(description: "The first autosave started")
        let saveCount = OSAllocatedUnfairLock(initialState: 0)
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            saveAction: { library, path, expectedRevision, data, stateURL, reauthorize in
                let first = saveCount.withLock { count in count += 1; return count == 1 }
                if first { pauseSave(entered: entered, until: resume) }
                return try HumanMarkdownSaveService.save(
                    library: library, path: path, expectedRevision: expectedRevision, data: data,
                    stateURL: stateURL, reauthorize: reauthorize
                )
            }
        )
        session.startAutosaving(after: .milliseconds(20))
        await session.open(document: loaded, in: workspace.library)
        session.updateText("First\r\nSecond\r\n")
        XCTAssertEqual(session.text, "First\nSecond\n")
        session.updateSelection(EditorSelection(location: 500, length: 10))
        XCTAssertEqual(session.selection.location, session.text.utf16.count)
        XCTAssertEqual(session.selection.length, 0)
        guard await waitForSaveEntry(entered) else { return }
        XCTAssertEqual(saveCount.withLock { $0 }, 1)
        XCTAssertEqual(session.saveState, .saving)
        session.updateText("First\nSecond\nThird\n")
        resume.signal()
        let closed = await session.close()
        XCTAssertTrue(closed)
        XCTAssertEqual(saveCount.withLock { $0 }, 2)
        XCTAssertEqual(try Data(contentsOf: url), Data(SourceTextCodec.utf8BOM) + Data("First\r\nSecond\r\nThird\r\n".utf8))
        await assertDraftMissing(loaded.id, in: workspace.draftStore)
    }

    func testAutosaveChecksTheRevisionAndLeavesConflictingEditsRecoverable() async throws {
        let workspace = try makeScratchWorkspace()
        let url = try writeUTF8("Original", to: "Field.md", in: workspace)
        let loaded = try loadDocument(relativePath: "Field.md", in: workspace)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        session.startAutosaving(after: .seconds(60))
        await session.open(document: loaded, in: workspace.library)
        session.updateText("My changes")
        try Data("Another app".utf8).write(to: url, options: .atomic)
        await session.flushAutosave()
        XCTAssertTrue(session.hasActiveConflict)
        XCTAssertEqual(session.text, "My changes")
        session.updateText("Review in progress")
        await session.flushAutosave()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Another app")
        let flushed = await session.prepareForQuit()
        XCTAssertTrue(flushed)
        let draft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draft?.editedText, "Review in progress")
        try Data("Original".utf8).write(to: url, options: .atomic)
        _ = await session.refreshFromDisk()
        XCTAssertFalse(session.hasActiveConflict)
        await session.flushAutosave()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Review in progress")
    }

    func testAutosaveRestartsAfterTheOriginalFileBecomesAvailableAgain() async throws {
        let workspace = try makeScratchWorkspace()
        let url = try writeUTF8("Original", to: "Offline.md", in: workspace)
        let loaded = try loadDocument(relativePath: "Offline.md", in: workspace)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        session.startAutosaving(after: .seconds(30))
        await session.open(document: loaded, in: workspace.library)
        session.updateText("Edited offline")
        try FileManager.default.removeItem(at: url)
        await session.flushAutosave()
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try Data("Original".utf8).write(to: url)
        _ = await session.refreshFromDisk()
        await session.flushAutosave()
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Edited offline")
    }

    func testRecoveryDoesNotAuthorizeAutosaveWhenTheOriginalRevisionReturns() async throws {
        for missing in [false, true] {
            let workspace = try makeScratchWorkspace()
            let url = try writeUTF8("Other revision", to: "Field.md", in: workspace)
            let document = try loadDocument(relativePath: "Field.md", in: workspace)
            let version = await workspace.draftStore.nextVersion(for: document.id)
            _ = try await workspace.draftStore.save(EditorDraft(
                documentID: document.id, baseRawData: Data("Original".utf8), editedText: "Private", version: version
            ))
            let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
            session.startAutosaving(after: .seconds(30))
            await session.open(document: document, in: workspace.library)
            if missing { try FileManager.default.removeItem(at: url) }
            let recovery = await session.recoverDraft()
            XCTAssertEqual(recovery, .recovered(hasConflict: !missing))
            XCTAssertEqual(session.text, "Private")
            try Data("Original".utf8).write(to: url)
            _ = await session.refreshFromDisk()
            XCTAssertFalse(session.hasActiveConflict)
            XCTAssertFalse(session.hasPendingAutosave)
            await session.flushAutosave()
            XCTAssertTrue(session.hasUnsavedChanges)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Original")
            if missing {
                session.updateText("Approved by editing")
                await session.flushAutosave()
            } else {
                _ = await session.save()
            }
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), missing ? "Approved by editing" : "Private")
            await session.close()
        }
    }

    func testTypingDuringReviewedConflictSaveContinuesAutosaving() async throws {
        let workspace = try makeScratchWorkspace()
        let url = try writeUTF8("Original", to: "Field.md", in: workspace)
        let loaded = try loadDocument(relativePath: "Field.md", in: workspace)
        let entered = XCTestExpectation(description: "The reviewed save started")
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            saveAction: { library, path, expectedRevision, data, stateURL, reauthorize in
                if data == Data("Reviewed".utf8) {
                    pauseSave(entered: entered, until: resume)
                }
                return try HumanMarkdownSaveService.save(
                    library: library, path: path, expectedRevision: expectedRevision, data: data,
                    stateURL: stateURL, reauthorize: reauthorize
                )
            }
        )
        session.startAutosaving(after: .seconds(30))
        await session.open(document: loaded, in: workspace.library)
        session.updateText("Mine")
        try Data("Theirs".utf8).write(to: url, options: .atomic)
        await session.flushAutosave()
        XCTAssertTrue(session.hasActiveConflict)
        session.updateText("Reviewed")
        let approved = Task { await session.saveAfterConflictReview() }
        guard await waitForSaveEntry(entered) else {
            approved.cancel()
            return
        }
        session.updateText("Reviewed and amended")
        resume.signal()
        guard case .saved = await approved.value else { return XCTFail("The reviewed version was not saved") }
        await session.flushAutosave()
        XCTAssertFalse(session.hasActiveConflict)
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Reviewed and amended")
    }

    func testAutosaveSkipsUnchangedOrRecoveredFilesAndFlushesBeforeRead() async throws {
        let workspace = try makeScratchWorkspace()
        let url = try writeUTF8("Original", to: "Field.md", in: workspace)
        let loaded = try loadDocument(relativePath: "Field.md", in: workspace)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        session.startAutosaving(after: .seconds(60))
        await session.open(document: loaded, in: workspace.library)
        let originalIdentity = try XCTUnwrap(LibraryFileSystem.fileIdentity(of: url))
        session.updateText("Temporary")
        XCTAssertTrue(session.hasPendingAutosave)
        session.updateText("Original")
        XCTAssertFalse(session.hasPendingAutosave)
        await session.flushAutosave()
        XCTAssertEqual(LibraryFileSystem.fileIdentity(of: url), originalIdentity)
        session.updateText("Visible in Read")
        let request = await session.returnToReader()
        XCTAssertEqual(request?.hasUnsavedChanges, false)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Visible in Read")
        await session.close()
        let current = try loadDocument(relativePath: "Field.md", in: workspace)
        let version = await workspace.draftStore.nextVersion(for: current.id)
        _ = try await workspace.draftStore.save(EditorDraft(documentID: current.id, baseRawData: Data("Visible in Read".utf8), editedText: "Private", version: version))
        await session.open(document: current, in: workspace.library)
        XCTAssertTrue(session.hasRecoverableDraft)
        await session.flushAutosave()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Visible in Read")

        // Recovering a draft of the current file waits for the next edit before saving it.
        let recovered = await session.recoverDraft()
        XCTAssertEqual(recovered, .recovered(hasConflict: false))
        XCTAssertEqual(session.text, "Private")
        XCTAssertFalse(session.hasPendingAutosave)
        await session.flushAutosave()
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Visible in Read")
    }

    func testUserEditsDuringAsyncSaveArePreservedAndRebasedOntoSavedRevision() async throws {
        let workspace = try makeScratchWorkspace()
        let fileURL = try writeUTF8("# Notes\n\nStart.\n", to: "notes.md", in: workspace)
        let loaded = try loadDocument(relativePath: "notes.md", in: workspace)

        let (session, entered, releaseSave) = makeGatedSaveSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        defer { releaseSave.signal() }

        var completions: [MarkdownEditorSaveCompletion] = []
        session.onSaveCompleted = { completions.append($0) }

        _ = await session.open(document: loaded, in: workspace.library)
        session.updateText("# Notes\n\nFirst edit.\n")

        let saveTask = Task { @MainActor in
            await session.save()
        }

        // Wait deterministically until the background save is in flight.
        guard await waitForSaveEntry(entered) else {
            saveTask.cancel()
            return
        }
        XCTAssertEqual(session.saveState, .saving)

        // User keeps typing while the async save is executing off MainActor.
        session.updateText("# Notes\n\nFirst edit + live typing during save.\n")
        releaseSave.signal()

        let outcome = await saveTask.value
        guard case .saved(let writeResult) = outcome else {
            return XCTFail("Expected in-flight save to succeed, got \(outcome)")
        }

        // Disk has the snapshot that was saved, while live buffer preserves concurrent typing.
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "# Notes\n\nFirst edit.\n")
        XCTAssertEqual(session.text, "# Notes\n\nFirst edit + live typing during save.\n")
        XCTAssertEqual(session.baseRevision, writeResult.revision)
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertEqual(session.saveState, .dirty)
        XCTAssertEqual(completions.first?.hasRemainingUnsavedChanges, true)

        // Rebased draft must be persisted with the new baseRevision and latest editedText.
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)
        let rebasedDraft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(rebasedDraft?.baseRevision, writeResult.revision)
        XCTAssertEqual(rebasedDraft?.editedText, "# Notes\n\nFirst edit + live typing during save.\n")
    }

    // MARK: - 8. Isolation Across Different Docs, Discard, Rename, Stale Save & Return Callback

    func testDraftsPreservedAcrossSwitchDiscardRenameStaleSaveAndReturnToReader() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Doc A\n\nOriginal A.\n", to: "a.md", in: workspace)
        _ = try writeUTF8("# Doc B\n\nOriginal B.\n", to: "b.md", in: workspace)

        let docA = try loadDocument(relativePath: "a.md", in: workspace)
        let docB = try loadDocument(relativePath: "b.md", in: workspace)

        let (session, entered, releaseSave) = makeGatedSaveSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        defer { releaseSave.signal() }

        // Edit Doc A and trigger an in-flight save, then type extra text and switch to Doc B!
        _ = await session.open(document: docA, in: workspace.library)
        session.updateText("# Doc A\n\nSaved A1.\n")

        let staleSaveTask = Task { @MainActor in
            await session.save()
        }

        guard await waitForSaveEntry(entered) else {
            staleSaveTask.cancel()
            return
        }

        // Type more into Doc A while save is in flight, then switch to Doc B.
        session.updateText("# Doc A\n\nUnsaved A2 after click.\n")
        let openBResult = await session.open(document: docB, in: workspace.library)
        guard case .opened(let openedID, _, _) = openBResult else {
            return XCTFail("Expected Doc B to open, got \(openBResult)")
        }
        XCTAssertEqual(openedID, docB.id)

        // Release Doc A's stale save: must NOT mutate Doc B and must NOT discard Doc A's newer A2 draft.
        releaseSave.signal()
        let staleOutcome = await staleSaveTask.value
        XCTAssertEqual(staleOutcome, .superseded)
        XCTAssertEqual(session.documentID, docB.id)
        XCTAssertEqual(session.text, "# Doc B\n\nOriginal B.\n")

        // Wait for queued stale discard check to settle, then verify A2 draft survived intact.
        _ = await session.flushDraft()
        let draftA = await workspace.draftStore.loadDraft(for: docA.id)
        XCTAssertEqual(draftA?.editedText, "# Doc A\n\nUnsaved A2 after click.\n")

        // Edit Doc B and test returnToReader callback flushes draft cleanly.
        var returnRequests: [MarkdownEditorReturnToReaderRequest] = []
        session.onReturnToReader = { returnRequests.append($0) }
        session.updateText("# Doc B\n\nEdited B.\n")
        session.updateSelection(EditorSelection(location: 2, length: 0))

        let returnReq = await session.returnToReader(sourceUTF16Offset: 9)
        XCTAssertEqual(returnReq?.documentID, docB.id)
        XCTAssertEqual(returnReq?.sourceUTF16Offset, 9)
        XCTAssertEqual(returnReq?.hasUnsavedChanges, true)
        XCTAssertEqual(returnReq?.draftFlushed, true)
        XCTAssertEqual(returnRequests, [try XCTUnwrap(returnReq)])
        let returnedDraft = await workspace.draftStore.loadDraft(for: docB.id)
        XCTAssertEqual(returnedDraft?.editedText, "# Doc B\n\nEdited B.\n")

        // External rename of Doc A -> renamed-a.md preserves Doc A's draft without affecting Doc B.
        let renamedAID = DocumentID(libraryID: workspace.library.id, relativePath: "renamed-a.md")
        let renameSucceeded = await session.handleExternalRenames([docA.id: renamedAID])
        XCTAssertTrue(renameSucceeded)
        let relocatedDraftA = await workspace.draftStore.loadDraft(for: renamedAID)
        XCTAssertEqual(relocatedDraftA?.editedText, "# Doc A\n\nUnsaved A2 after click.\n")

        // Discarding Doc B's draft after reopen must not delete renamed-a.md's draft.
        _ = await session.close()
        _ = await session.open(document: docB, in: workspace.library)
        let discardB = await session.discardDraft()
        XCTAssertEqual(discardB, .discarded)
        await assertDraftMissing(docB.id, in: workspace.draftStore)
        let renamedDraft = await workspace.draftStore.loadDraft(for: renamedAID)
        XCTAssertNotNil(renamedDraft)
    }

    // MARK: - 9. Draft Store Failure Surfaces Visibly Without Dropping In-Memory Edits

    func testDraftPersistenceFailureSurfacesVisiblyAndPreservesInMemoryEdits() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Safe\n\nInitial.\n", to: "safe.md", in: workspace)
        let loaded = try loadDocument(relativePath: "safe.md", in: workspace)

        // Replace Drafts directory path with a regular file before open so storage is genuinely blocked.
        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsURL, options: .atomic)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 5_000_000
        )
        let openResult = await session.open(document: loaded, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = openResult else {
            return XCTFail("Expected open to succeed with visible storage error, got \(openResult)")
        }
        // Blocked storage must never masquerade as a recoverable draft.
        XCTAssertFalse(hasRecoverable)
        XCTAssertFalse(session.hasRecoverableDraft)
        XCTAssertNil(session.draftRecovery)
        XCTAssertTrue(session.isEditable)
        XCTAssertNotNil(session.lastDraftPersistenceError)
        XCTAssertNotNil(session.statusMessage)

        session.updateText("# Safe\n\nEdited despite draft store failure.\n")

        let flushResult = await session.flushDraft()
        XCTAssertFalse(flushResult)
        XCTAssertNotNil(session.lastDraftPersistenceError)
        XCTAssertNotNil(session.statusMessage)
        XCTAssertEqual(session.text, "# Safe\n\nEdited despite draft store failure.\n")
        XCTAssertTrue(session.hasUnsavedChanges)

        // Closing while blocked keeps edits safely in memory instead of dropping them.
        let blockedClose = await session.close()
        XCTAssertFalse(blockedClose)
        XCTAssertTrue(session.isOpen)
        XCTAssertEqual(session.text, "# Safe\n\nEdited despite draft store failure.\n")

        // Removing the blocker allows subsequent flush to succeed and clear the draft error.
        try FileManager.default.removeItem(at: draftsURL)
        let retryFlush = await session.flushDraft()
        XCTAssertTrue(retryFlush)
        XCTAssertNil(session.lastDraftPersistenceError)
        XCTAssertNil(session.statusMessage)
        let recovered = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(recovered?.editedText, "# Safe\n\nEdited despite draft store failure.\n")

        let closedCleanly = await session.close()
        XCTAssertTrue(closedCleanly)
    }

    func testDraftPersistenceFailureInstalledAfterOpenIsVisibleRetryableAndBlocksUnsafeCloseOrSwitch() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Doc A\n\nInitial A.\n", to: "after-open-a.md", in: workspace)
        _ = try writeUTF8("# Doc B\n\nInitial B.\n", to: "after-open-b.md", in: workspace)
        let docA = try loadDocument(relativePath: "after-open-a.md", in: workspace)
        let docB = try loadDocument(relativePath: "after-open-b.md", in: workspace)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let openResult = await session.open(document: docA, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = openResult else {
            return XCTFail("Expected clean open, got \(openResult)")
        }
        XCTAssertFalse(hasRecoverable)
        XCTAssertNil(session.lastDraftPersistenceError)
        XCTAssertNil(session.statusMessage)
        XCTAssertTrue(session.isEditable)

        // Install blocker AFTER successful open.
        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsURL, options: .atomic)

        session.updateText("# Doc A\n\nEdited after blocker installed.\n")

        let failedFlush = await session.flushDraft()
        XCTAssertFalse(failedFlush)
        XCTAssertNotNil(session.lastDraftPersistenceError)
        XCTAssertNotNil(session.statusMessage)
        XCTAssertEqual(session.text, "# Doc A\n\nEdited after blocker installed.\n")

        // Switching and closing must fail visibly without dropping in-memory edits.
        let blockedSwitch = await session.open(document: docB, in: workspace.library)
        guard case .rejected(.outgoingDraftNotPersisted) = blockedSwitch else {
            return XCTFail("Expected switch to fail closed while draft storage is blocked, got \(blockedSwitch)")
        }
        XCTAssertEqual(session.documentID, docA.id)
        XCTAssertEqual(session.text, "# Doc A\n\nEdited after blocker installed.\n")

        let blockedClose = await session.close()
        XCTAssertFalse(blockedClose)
        XCTAssertEqual(session.documentID, docA.id)

        // Clearing the blocker makes retry succeed cleanly and unlocks switching.
        try FileManager.default.removeItem(at: draftsURL)
        let retryFlush = await session.flushDraft()
        XCTAssertTrue(retryFlush)
        XCTAssertNil(session.lastDraftPersistenceError)
        XCTAssertNil(session.statusMessage)

        let draftA = await workspace.draftStore.loadDraft(for: docA.id)
        XCTAssertEqual(draftA?.editedText, "# Doc A\n\nEdited after blocker installed.\n")

        let switchResult = await session.open(document: docB, in: workspace.library)
        guard case .opened(let openedID, _, _) = switchResult else {
            return XCTFail("Expected switch to succeed once draft persisted, got \(switchResult)")
        }
        XCTAssertEqual(openedID, docB.id)
    }

    func testRetryAfterStorageFailureProtectsDraftThatAppearedWhileUnavailable() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("Base", to: "retry.md", in: workspace)
        let loaded = try loadDocument(relativePath: "retry.md", in: workspace)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        _ = await session.open(document: loaded, in: workspace.library)
        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsURL, options: .atomic)
        session.updateText("Local")
        let failed = await session.flushDraft()
        XCTAssertFalse(failed)

        try FileManager.default.removeItem(at: draftsURL)
        let other = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: EditorDraftStore(stateURL: workspace.stateURL))
        _ = await other.open(document: loaded, in: workspace.library)
        other.updateText("Earlier")
        let closed = await other.close()
        XCTAssertTrue(closed)

        let retry = await session.flushDraft()
        XCTAssertFalse(retry)
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertEqual(session.text, "Local")
        let preserved = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(preserved?.editedText, "Earlier")
    }

    func testPriorUnreadableDraftIsPreservedAndCannotBeOverwrittenUntilDiscarded() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Preserved\n\nOriginal.\n", to: "unreadable-draft.md", in: workspace)
        let loaded = try loadDocument(relativePath: "unreadable-draft.md", in: workspace)

        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try FileManager.default.createDirectory(at: draftsURL, withIntermediateDirectories: true)
        let draftFileURL = workspace.draftStore.draftFileURL(for: loaded.id)
        // Use a separate store so the session's own store hasn't seen this version.
        _ = try await EditorDraftStore(stateURL: workspace.stateURL).save(
            EditorDraft(documentID: loaded.id, baseRawData: Data("# Preserved\n\nOriginal.\n".utf8), editedText: "Earlier edits", version: 1)
        )
        let priorBytes = try Data(contentsOf: draftFileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftFileURL.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: draftFileURL.path)
        }
        try XCTSkipIf(Darwin.access(draftFileURL.path, R_OK) == 0, "This process can read the draft despite its permissions.")
        guard case .invalid(.unreadableFile) = await workspace.draftStore.loadResult(for: loaded.id) else {
            return XCTFail("Expected an unreadable draft")
        }

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let openResult = await session.open(document: loaded, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = openResult else {
            return XCTFail("Expected open to surface unreadable prior draft, got \(openResult)")
        }
        XCTAssertTrue(hasRecoverable)
        XCTAssertTrue(session.hasRecoverableDraft)
        XCTAssertEqual(session.draftRecovery?.canRecover, false)
        XCTAssertEqual(session.draftRecovery?.canDiscard, true)
        XCTAssertFalse(session.isEditable)
        XCTAssertFalse(session.paneState.isEditable)
        XCTAssertNil(session.lastDraftPersistenceError)

        // Edits and save must be gated while the unreadable prior draft is pending.
        session.updateText("# Preserved\n\nAttempted overwrite.\n")
        XCTAssertEqual(session.text, "# Preserved\n\nOriginal.\n")
        XCTAssertFalse(session.hasUnsavedChanges)
        let gatedSaveOutcome = await session.save()
        XCTAssertEqual(gatedSaveOutcome, .unavailable)

        let recoverOutcome = await session.recoverDraft()
        guard case .failed = recoverOutcome else {
            return XCTFail("Expected unreadable draft recovery to fail, got \(recoverOutcome)")
        }

        // Closing without discarding must preserve the unreadable draft file untouched on disk.
        let closed = await session.close()
        XCTAssertTrue(closed)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: draftFileURL.path)
        XCTAssertEqual(try Data(contentsOf: draftFileURL), priorBytes)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftFileURL.path)

        // Reopen and explicitly discard to remove the unreadable draft and unlock editing.
        _ = await session.open(document: loaded, in: workspace.library)
        XCTAssertFalse(session.isEditable)
        let discardOutcome = await session.discardDraft()
        XCTAssertEqual(discardOutcome, .discarded)
        XCTAssertFalse(session.hasRecoverableDraft)
        XCTAssertTrue(session.isEditable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: draftFileURL.path))

        session.updateText("# Preserved\n\nFresh edit after deliberate discard.\n")
        XCTAssertEqual(session.text, "# Preserved\n\nFresh edit after deliberate discard.\n")
        let freshFlushed = await session.flushDraft()
        XCTAssertTrue(freshFlushed)
        let freshDraft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(freshDraft?.editedText, "# Preserved\n\nFresh edit after deliberate discard.\n")
    }

    func testEquivalentSpellingAfterAtomicReplacementStillRecovers() async throws {
        let workspace = try makeScratchWorkspace()
        let file = try writeUTF8("Original", to: "café.md", in: workspace)
        let loaded = try loadDocument(relativePath: "café.md", in: workspace)
        let alternate = DocumentID(libraryID: workspace.library.id, relativePath: "cafe\u{301}.md")
        let draft = EditorDraft(documentID: alternate, baseRawData: Data("Original".utf8), editedText: "Private edits",
                                baseFilesystemIdentity: FilesystemIdentity(systemNumber: 1, fileNumber: 1))
        try await workspace.draftStore.save(draft)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        _ = await session.open(document: loaded, in: workspace.library)
        XCTAssertEqual(session.draftRecovery?.canRecover, true)
        let result = await session.recoverDraft()
        XCTAssertEqual(result, .recovered(hasConflict: false))
        session.updateText("Edited again")
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)
        let preserved = await workspace.draftStore.loadDraft(for: alternate)
        XCTAssertEqual(preserved?.editedText, "Edited again")
        XCTAssertEqual(try Data(contentsOf: file), draft.baseRawData)
        guard case .saved = await session.save() else { return XCTFail("Unable to save recovered edits") }
        XCTAssertEqual(try Data(contentsOf: file), Data("Edited again".utf8))
        await assertDraftMissing(alternate, in: workspace.draftStore)
    }

    func testPendingRecoveryGatesEditsUntilDeliberateChoicePreventingSilentLoss() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Draft Gate\n\nBase v1.\n", to: "gated.md", in: workspace)
        let loaded = try loadDocument(relativePath: "gated.md", in: workspace)

        let session1 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session1.open(document: loaded, in: workspace.library)
        session1.updateText("# Draft Gate\n\nSaved draft from earlier.\n")
        let session1Closed = await session1.close()
        XCTAssertTrue(session1Closed)

        let session2 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: EditorDraftStore(stateURL: workspace.stateURL),
            draftDebounceNanoseconds: 10_000_000_000
        )
        let reopenResult = await session2.open(document: loaded, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = reopenResult else {
            return XCTFail("Expected reopen with recoverable draft, got \(reopenResult)")
        }
        XCTAssertTrue(hasRecoverable)
        XCTAssertFalse(session2.isEditable)
        XCTAssertFalse(session2.paneState.isEditable)
        XCTAssertFalse(session2.paneState.canSave)

        // All edit surfaces are gated until the writer clicks Recover or Discard.
        session2.updateText("# Draft Gate\n\nWould be lost.\n")
        XCTAssertEqual(session2.text, "# Draft Gate\n\nBase v1.\n")
        XCTAssertFalse(session2.hasUnsavedChanges)
        XCTAssertEqual(session2.saveState, .clean)
        XCTAssertNotNil(session2.statusMessage)
        let gatedSaveOutcome = await session2.save()
        XCTAssertEqual(gatedSaveOutcome, .unavailable)

        // External reload while recovery is pending must keep edits gated.
        _ = try writeUTF8("# Draft Gate\n\nBase v2 on disk.\n", to: "gated.md", in: workspace)
        let reloadOutcome = await session2.handleExternalChange(for: loaded.id)
        guard case .reloaded = reloadOutcome else {
            return XCTFail("Expected clean reload while recovery pending, got \(reloadOutcome)")
        }
        XCTAssertFalse(session2.isEditable)
        XCTAssertTrue(session2.hasRecoverableDraft)

        // Navigating away/closing leaves the prior draft intact on disk.
        let session2Closed = await session2.close()
        XCTAssertTrue(session2Closed)
        let intactDraft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(intactDraft?.editedText, "# Draft Gate\n\nSaved draft from earlier.\n")

        // Deliberate recovery unlocks editing.
        let loadedV2 = try loadDocument(relativePath: "gated.md", in: workspace)
        _ = await session2.open(document: loadedV2, in: workspace.library)
        let recovered = await session2.recoverDraft()
        XCTAssertEqual(recovered, .recovered(hasConflict: true))
        XCTAssertTrue(session2.isEditable)
        session2.updateText("# Draft Gate\n\nMerged after deliberate recovery.\n")
        XCTAssertEqual(session2.text, "# Draft Gate\n\nMerged after deliberate recovery.\n")
    }

    // MARK: - 10. Relaunch Recovery With External Disk Change -> Conflict & Use Disk Version

    func testRelaunchRecoveryWithExternalDiskChangeEntersConflictAndUseDiskVersionResolves() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Plan\n\nBase v1.\n", to: "relaunch-conflict.md", in: workspace)
        let loadedV1 = try loadDocument(relativePath: "relaunch-conflict.md", in: workspace)

        let session1 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session1.open(document: loadedV1, in: workspace.library)
        session1.updateText("# Plan\n\nHuman draft before quit.\n")
        let quitPrepared = await session1.prepareForQuit()
        XCTAssertTrue(quitPrepared)
        _ = await session1.close()

        // While app is closed, an agent updates the file on disk to v2.
        _ = try writeUTF8("🎒 Plan\n\nAgent revision while closed.\n", to: "relaunch-conflict.md", in: workspace)
        let loadedV2 = try loadDocument(relativePath: "relaunch-conflict.md", in: workspace)

        let session2 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: EditorDraftStore(stateURL: workspace.stateURL)
        )
        let openResult = await session2.open(document: loadedV2, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = openResult else {
            return XCTFail("Expected open to succeed, got \(openResult)")
        }
        XCTAssertTrue(hasRecoverable)

        let recovery = await session2.recoverDraft()
        XCTAssertEqual(recovery, .recovered(hasConflict: true))
        XCTAssertEqual(session2.saveState, .conflict)
        XCTAssertEqual(session2.text, "# Plan\n\nHuman draft before quit.\n")
        XCTAssertEqual(session2.conflict?.diskText, "🎒 Plan\n\nAgent revision while closed.\n")

        // Choosing "Use Disk Version" adopts v2 and discards the persisted draft.
        // Offset 1 in the draft falls inside the saved file's leading emoji.
        session2.updateSelection(EditorSelection(location: 1))
        let usedDisk = await session2.useDiskVersion()
        XCTAssertEqual(session2.selection, EditorSelection(location: 0, length: 0))
        XCTAssertTrue(usedDisk)
        XCTAssertFalse(session2.hasActiveConflict)
        XCTAssertEqual(session2.saveState, .clean)
        XCTAssertEqual(session2.text, "🎒 Plan\n\nAgent revision while closed.\n")
        await assertDraftMissing(loadedV2.id, in: workspace.draftStore)
    }

    // MARK: - 11. Clean External Reload Without Losing Cursor Safety

    func testCleanExternalChangeReloadsWithoutConflictAndIgnoresDifferentDocument() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Guide\n\nV1.\n", to: "guide.md", in: workspace)
        let loaded = try loadDocument(relativePath: "guide.md", in: workspace)

        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        _ = await session.open(document: loaded, in: workspace.library)
        session.updateSelection(EditorSelection(location: 8, length: 0))

        // Different document notifications are ignored.
        let otherID = DocumentID(libraryID: workspace.library.id, relativePath: "other.md")
        let ignored = await session.handleExternalChange(for: otherID)
        XCTAssertEqual(ignored, .ignored)

        // External write to clean document reloads automatically.
        let v2Text = "# Guide\n\nV2 updated by agent.\n"
        _ = try writeUTF8(v2Text, to: "guide.md", in: workspace)
        let v2Rev = DocumentRevisionHasher.sha256Hex(data: Data(v2Text.utf8))

        let reloadOutcome = await session.handleExternalChange(for: loaded.id, currentRevision: v2Rev)
        XCTAssertEqual(reloadOutcome, .reloaded(revision: v2Rev))
        XCTAssertEqual(session.text, v2Text)
        XCTAssertEqual(session.baseRevision, v2Rev)
        XCTAssertEqual(session.saveState, .clean)
        XCTAssertFalse(session.hasActiveConflict)
        XCTAssertEqual(session.selection, EditorSelection(location: 8, length: 0))

        // Text added above the cursor moves it along with the text it was in.
        let v3Text = "> " + v2Text
        try writeUTF8(v3Text, to: "guide.md", in: workspace)
        let shifted = await session.handleExternalChange(for: loaded.id, currentRevision: sha256(v3Text))
        XCTAssertEqual(shifted, .reloaded(revision: sha256(v3Text)))
        XCTAssertEqual(session.selection, EditorSelection(location: 10, length: 0))
    }

    // MARK: - 12. Regression Tests: No Spin, Undo Before Autosave, Switch While Saving & Save/Rename

    func testAlreadyPersistedDirtyDraftCloseAndSwitchDoNotSpinOrRewrite() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Alpha\n\nOriginal.\n", to: "alpha.md", in: workspace)
        _ = try writeUTF8("# Beta\n\nOriginal.\n", to: "beta.md", in: workspace)
        let docA = try loadDocument(relativePath: "alpha.md", in: workspace)
        let docB = try loadDocument(relativePath: "beta.md", in: workspace)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session.open(document: docA, in: workspace.library)
        session.updateText("# Alpha\n\nDirty draft.\n")
        XCTAssertTrue(session.needsFlushBeforeQuit)

        let flushedA = await session.flushDraft()
        XCTAssertTrue(flushedA)
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertFalse(session.needsFlushBeforeQuit)
        let versionBeforeSwitch = await workspace.draftStore.loadDraft(for: docA.id)?.version
        XCTAssertEqual(versionBeforeSwitch, 1)

        // Switching away from an already-persisted dirty draft must not spin or bump version.
        let openB = await session.open(document: docB, in: workspace.library)
        guard case .opened(let openedID, _, _) = openB else {
            return XCTFail("Expected Doc B to open cleanly, got \(openB)")
        }
        XCTAssertEqual(openedID, docB.id)
        let versionAfterSwitch = await workspace.draftStore.loadDraft(for: docA.id)?.version
        XCTAssertEqual(versionAfterSwitch, 1)

        // Closing after prepareForQuit on an already-persisted dirty draft must not spin or rewrite.
        session.updateText("# Beta\n\nDirty beta.\n")
        let quitPrepared = await session.prepareForQuit()
        XCTAssertTrue(quitPrepared)
        XCTAssertFalse(session.needsFlushBeforeQuit)
        let betaVersionBeforeClose = await workspace.draftStore.loadDraft(for: docB.id)?.version
        XCTAssertEqual(betaVersionBeforeClose, 1)

        let betaClosed = await session.close()
        XCTAssertTrue(betaClosed)
        let betaVersionAfterClose = await workspace.draftStore.loadDraft(for: docB.id)?.version
        XCTAssertEqual(betaVersionAfterClose, 1)
    }

    func testUndoToCleanBeforeInFlightAutosaveCompletesLeavesNoStaleDraft() async throws {
        let workspace = try makeScratchWorkspace()
        let baseText = "# Undo\n\nClean base.\n"
        _ = try writeUTF8(baseText, to: "undo.md", in: workspace)
        let loaded = try loadDocument(relativePath: "undo.md", in: workspace)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session.open(document: loaded, in: workspace.library)
        session.updateText("# Undo\n\nTemporary edit.\n")

        // Kick off draft persistence, then immediately undo back to the clean base before it finishes.
        let inFlightFlush = Task { @MainActor in
            await session.flushDraft()
        }
        await Task.yield()
        session.updateText(baseText)
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual(session.saveState, .clean)

        _ = await inFlightFlush.value
        let closedCleanly = await session.close()
        XCTAssertTrue(closedCleanly)

        await assertDraftMissing(loaded.id, in: workspace.draftStore)

        let reopenResult = await session.open(document: loaded, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = reopenResult else {
            return XCTFail("Expected clean reopen after undo, got \(reopenResult)")
        }
        XCTAssertFalse(hasRecoverable)
    }

    func testSwitchAwayWhileSavingWithoutExtraEditsLeavesNoStaleRecovery() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Doc A\n\nBase A.\n", to: "switch-save-a.md", in: workspace)
        _ = try writeUTF8("# Doc B\n\nBase B.\n", to: "switch-save-b.md", in: workspace)
        let docA = try loadDocument(relativePath: "switch-save-a.md", in: workspace)
        let docB = try loadDocument(relativePath: "switch-save-b.md", in: workspace)

        let (session, entered, releaseSave) = makeGatedSaveSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        defer { releaseSave.signal() }

        _ = await session.open(document: docA, in: workspace.library)
        session.updateText("# Doc A\n\nSaved A1.\n")

        let saveTask = Task { @MainActor in
            await session.save()
        }
        guard await waitForSaveEntry(entered) else {
            saveTask.cancel()
            return
        }
        XCTAssertEqual(session.saveState, .saving)

        let preSaveVersion = await workspace.draftStore.loadDraft(for: docA.id)?.version
        XCTAssertEqual(preSaveVersion, 1)

        // Switch away while save is in flight without additional edits.
        let openB = await session.open(document: docB, in: workspace.library)
        guard case .opened(let openedID, _, _) = openB else {
            return XCTFail("Expected Doc B to open while Doc A saves, got \(openB)")
        }
        XCTAssertEqual(openedID, docB.id)
        // Switching must not have written a bogus v2 draft for unchanged text.
        let versionBeforeSaveCompletes = await workspace.draftStore.loadDraft(for: docA.id)?.version
        XCTAssertEqual(versionBeforeSaveCompletes, 1)

        releaseSave.signal()
        let staleOutcome = await saveTask.value
        XCTAssertEqual(staleOutcome, .superseded)
        let drainedAfterSave = await session.flushDraft()
        XCTAssertTrue(drainedAfterSave)

        // Completed save must clean up Doc A's pre-save draft so reopening shows no stale recovery.
        await assertDraftMissing(docA.id, in: workspace.draftStore)
        let reloadedDocA = try loadDocument(relativePath: "switch-save-a.md", in: workspace)
        let reopenA = await session.open(document: reloadedDocA, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = reopenA else {
            return XCTFail("Expected clean reopen of Doc A, got \(reopenA)")
        }
        XCTAssertFalse(hasRecoverable)
        XCTAssertEqual(session.text, "# Doc A\n\nSaved A1.\n")
    }

    func testConcurrentSaveAndExternalRenameSerializeCleanlyWithoutHanging() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Rename Me\n\nOriginal.\n", to: "old-name.md", in: workspace)
        let docOld = try loadDocument(relativePath: "old-name.md", in: workspace)
        let docNewID = DocumentID(libraryID: workspace.library.id, relativePath: "new-name.md")

        let saved = XCTestExpectation(description: "The save finished")
        let renamed = XCTestExpectation(description: "The rename finished")
        let (session, entered, releaseSave) = makeGatedSaveSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        defer { releaseSave.signal() }

        _ = await session.open(document: docOld, in: workspace.library)
        session.updateText("# Rename Me\n\nSaved snapshot.\n")

        let saveTask = Task { @MainActor in
            defer { saved.fulfill() }
            return await session.save()
        }
        guard await waitForSaveEntry(entered) else {
            saveTask.cancel()
            return
        }
        XCTAssertEqual(session.saveState, .saving)

        // Type concurrent edits and trigger external rename while save is still in flight.
        session.updateText("# Rename Me\n\nTyped during save.\n")
        // The session signals right before it awaits the save, with no suspension in between.
        let waiting = XCTestExpectation(description: "The rename is waiting for the save")
        session.beforeSaveWaitForTesting = { waiting.fulfill() }
        let renameTask = Task { @MainActor in
            defer { renamed.fulfill() }
            return await session.handleExternalRenames([docOld.id: docNewID])
        }
        let reachedWait = await XCTWaiter.fulfillment(of: [waiting], timeout: 5)
        guard reachedWait == .completed else {
            saveTask.cancel()
            renameTask.cancel()
            return XCTFail("The rename never waited for the save.")
        }
        XCTAssertEqual(session.saveState, .saving)
        XCTAssertEqual(session.documentID, docOld.id)

        releaseSave.signal()
        let finished = await XCTWaiter.fulfillment(of: [saved, renamed], timeout: 10)
        guard finished == .completed else {
            saveTask.cancel()
            renameTask.cancel()
            return XCTFail("The save and rename didn’t finish after the gate opened.")
        }
        let saveOutcome = await saveTask.value
        let renameOK = await renameTask.value

        guard case .saved(let writeResult) = saveOutcome else {
            return XCTFail("Expected in-flight save to succeed before rename settles, got \(saveOutcome)")
        }
        XCTAssertTrue(renameOK)
        XCTAssertEqual(session.documentID, docNewID)
        XCTAssertEqual(session.saveState, .dirty)
        XCTAssertEqual(session.text, "# Rename Me\n\nTyped during save.\n")
        XCTAssertEqual(session.baseRevision, writeResult.revision)

        let relocatedDraft = await workspace.draftStore.loadDraft(for: docNewID)
        XCTAssertEqual(relocatedDraft?.editedText, "# Rename Me\n\nTyped during save.\n")
        XCTAssertEqual(relocatedDraft?.baseRevision, writeResult.revision)
        await assertDraftMissing(docOld.id, in: workspace.draftStore)
    }

    func testTemporarilyBlockedDraftsDirectoryPreservesHiddenPriorDraftAfterUnblock() async throws {
        let workspace = try makeScratchWorkspace()
        _ = try writeUTF8("# Hidden Draft\n\nBase.\n", to: "hidden-draft.md", in: workspace)
        let loaded = try loadDocument(relativePath: "hidden-draft.md", in: workspace)

        let session1 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session1.open(document: loaded, in: workspace.library)
        session1.updateText("# Hidden Draft\n\nImportant earlier draft.\n")
        let closed1 = await session1.close()
        XCTAssertTrue(closed1)

        // Temporarily block Drafts/ permissions before relaunching with a fresh draft store.
        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftsURL.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsURL.path)
        }
        try XCTSkipIf(Darwin.access(draftsURL.path, R_OK | X_OK) == 0, "The process can still read and traverse the drafts folder.")

        let relaunchedStore = EditorDraftStore(stateURL: workspace.stateURL)
        let session2 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: relaunchedStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let openResult = await session2.open(document: loaded, in: workspace.library)
        guard case .opened(_, _, let hasRecoverable) = openResult else {
            return XCTFail("Expected open to succeed with visible storage error, got \(openResult)")
        }
        XCTAssertFalse(hasRecoverable)
        XCTAssertTrue(session2.isEditable)
        XCTAssertNotNil(session2.lastDraftPersistenceError)

        session2.updateText("# Hidden Draft\n\nNew edit while blocked.\n")
        let blockedFlush = await session2.flushDraft()
        XCTAssertFalse(blockedFlush)

        // Restoring Drafts/ permissions must not silently overwrite the hidden prior draft.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsURL.path)
        let retryFlush = await session2.flushDraft()
        XCTAssertFalse(retryFlush)
        XCTAssertNotNil(session2.lastDraftPersistenceError)
        XCTAssertEqual(session2.text, "# Hidden Draft\n\nNew edit while blocked.\n")

        let preservedPriorDraft = await relaunchedStore.loadDraft(for: loaded.id)
        XCTAssertEqual(preservedPriorDraft?.editedText, "# Hidden Draft\n\nImportant earlier draft.\n")

        // Undoing back to clean base when no draft was persisted for session2 allows clean close.
        session2.updateText("# Hidden Draft\n\nBase.\n")
        XCTAssertFalse(session2.hasUnsavedChanges)
        let closed2 = await session2.close()
        XCTAssertTrue(closed2)

        let stillPreserved = await relaunchedStore.loadDraft(for: loaded.id)
        XCTAssertEqual(stillPreserved?.editedText, "# Hidden Draft\n\nImportant earlier draft.\n")
    }

    // MARK: - 14. Restored File Recovery Past Fast-Path .unchanged

    func testRestoredFileWithMatchingRevisionRecoversFromMissingAndFailedStates() async throws {
        let workspace = try makeScratchWorkspace()

        // Sub-case A: Clean document deleted then restored with exact same bytes/revision.
        let cleanText = "# Restorable\n\nIdentical bytes.\n"
        let cleanURL = try writeUTF8(cleanText, to: "clean-restore.md", in: workspace)
        let cleanRev = DocumentRevisionHasher.sha256Hex(data: Data(cleanText.utf8))
        let cleanLoaded = try loadDocument(relativePath: "clean-restore.md", in: workspace)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        guard case .opened = await session.open(document: cleanLoaded, in: workspace.library) else {
            return XCTFail("Expected clean-restore.md to open")
        }

        try FileManager.default.removeItem(at: cleanURL)
        let missingOutcome = await session.handleExternalChange(for: cleanLoaded.id)
        XCTAssertEqual(missingOutcome, .fileMissing)
        XCTAssertFalse(session.isEditable)
        if case .failed = session.saveState {
        } else {
            XCTFail("Expected .failed saveState when clean file is missing, got \(session.saveState)")
        }

        _ = try writeUTF8(cleanText, to: "clean-restore.md", in: workspace)
        let restoredClean = await session.handleExternalChange(
            for: cleanLoaded.id,
            currentRevision: cleanRev
        )
        XCTAssertEqual(restoredClean, .unchanged)
        XCTAssertTrue(session.isEditable)
        XCTAssertEqual(session.saveState, .clean)

        let editedAfterRestore = "# Restorable\n\nEdited after restore.\n"
        session.updateText(editedAfterRestore)
        XCTAssertEqual(session.text, editedAfterRestore)
        guard case .saved = await session.save() else {
            return XCTFail("Expected save after restore to succeed")
        }
        XCTAssertEqual(try String(contentsOf: cleanURL, encoding: .utf8), editedAfterRestore)

        // Sub-case B: Dirty document deleted then restored with exact same base revision.
        let dirtyBase = "# Dirty Restore\n\nBase.\n"
        let dirtyURL = try writeUTF8(dirtyBase, to: "dirty-restore.md", in: workspace)
        let dirtyRev = DocumentRevisionHasher.sha256Hex(data: Data(dirtyBase.utf8))
        let dirtyLoaded = try loadDocument(relativePath: "dirty-restore.md", in: workspace)

        let dirtySession = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await dirtySession.open(document: dirtyLoaded, in: workspace.library)
        let unsavedEdit = "# Dirty Restore\n\nUnsaved human edit.\n"
        dirtySession.updateText(unsavedEdit)

        try FileManager.default.removeItem(at: dirtyURL)
        let dirtyMissing = await dirtySession.handleExternalChange(for: dirtyLoaded.id)
        XCTAssertEqual(dirtyMissing, .fileMissing)
        if case .failed = dirtySession.saveState {
        } else {
            XCTFail("Expected .failed saveState when dirty file is missing, got \(dirtySession.saveState)")
        }

        _ = try writeUTF8(dirtyBase, to: "dirty-restore.md", in: workspace)
        let dirtyRestored = await dirtySession.handleExternalChange(
            for: dirtyLoaded.id,
            currentRevision: dirtyRev
        )
        XCTAssertEqual(dirtyRestored, .unchanged)
        XCTAssertTrue(dirtySession.isEditable)
        XCTAssertEqual(dirtySession.saveState, .dirty)
        XCTAssertEqual(dirtySession.text, unsavedEdit)
        guard case .saved = await dirtySession.save() else {
            return XCTFail("Expected save after dirty restore to succeed")
        }
        XCTAssertEqual(try String(contentsOf: dirtyURL, encoding: .utf8), unsavedEdit)

        // Sub-case C: Active conflict file deleted then restored with exact same conflicting revision.
        let conflictBase = "# Conflict Restore\n\nBase.\n"
        let externalV2 = "# Conflict Restore\n\nAgent v2.\n"
        let conflictURL = try writeUTF8(conflictBase, to: "conflict-restore.md", in: workspace)
        let v2Rev = DocumentRevisionHasher.sha256Hex(data: Data(externalV2.utf8))
        let conflictLoaded = try loadDocument(relativePath: "conflict-restore.md", in: workspace)

        let conflictSession = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await conflictSession.open(document: conflictLoaded, in: workspace.library)
        let localConflictEdit = "# Conflict Restore\n\nHuman v2.\n"
        conflictSession.updateText(localConflictEdit)

        _ = try writeUTF8(externalV2, to: "conflict-restore.md", in: workspace)
        let conflictOutcome = await conflictSession.handleExternalChange(
            for: conflictLoaded.id,
            currentRevision: v2Rev
        )
        XCTAssertEqual(conflictOutcome, .conflictDetected(diskRevision: v2Rev))
        XCTAssertEqual(conflictSession.saveState, .conflict)

        try FileManager.default.removeItem(at: conflictURL)
        let missingInConflict = await conflictSession.handleExternalChange(for: conflictLoaded.id)
        XCTAssertEqual(missingInConflict, .fileMissing)
        if case .failed = conflictSession.saveState {
        } else {
            XCTFail("Expected .failed saveState when conflicted file is missing, got \(conflictSession.saveState)")
        }

        _ = try writeUTF8(externalV2, to: "conflict-restore.md", in: workspace)
        let restoredConflict = await conflictSession.handleExternalChange(
            for: conflictLoaded.id,
            currentRevision: v2Rev
        )
        XCTAssertEqual(restoredConflict, .unchanged)
        XCTAssertTrue(conflictSession.isEditable)
        XCTAssertEqual(conflictSession.saveState, .conflict)
        XCTAssertTrue(conflictSession.hasActiveConflict)
        XCTAssertEqual(conflictSession.comparedDiskRevision, v2Rev)

        guard case .saved = await conflictSession.saveAfterConflictReview() else {
            return XCTFail("Expected saveAfterConflictReview to succeed after conflict file restored")
        }
        XCTAssertEqual(try String(contentsOf: conflictURL, encoding: .utf8), localConflictEdit)
    }

    // MARK: - 15. Blocking Save Offloaded From Cooperative Pool & Shared Actor Reads

    func testDiskSaveDoesNotOccupyASwiftTask() async throws {
        let workspace = try makeScratchWorkspace()
        let base = Data("Original".utf8)
        try writeData(base, to: "note.md", in: workspace.libraryURL)
        let decoded = try XCTUnwrap(SourceTextCodec.decode(base))
        let ranInTask = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let result = await MarkdownEditorDiskIO(stateURL: workspace.stateURL).encodeAndSave(
            library: workspace.library,
            relativePath: "note.md",
            expectedRevision: DocumentRevisionHasher.sha256Hex(data: base),
            editedText: "Saved",
            referenceEditorText: decoded.editorText,
            referenceRawData: base,
            referenceProfile: decoded.profile,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes,
            saveAction: { library, path, expectedRevision, data, stateURL, reauthorize in
                let inTask = withUnsafeCurrentTask { $0 != nil }
                ranInTask.withLock { $0 = inTask }
                return try HumanMarkdownSaveService.save(
                    library: library, path: path, expectedRevision: expectedRevision, data: data,
                    stateURL: stateURL, reauthorize: reauthorize
                )
            }
        )
        guard case .saved = result else { return XCTFail("Expected the save to succeed, got \(result)") }
        XCTAssertEqual(ranInTask.withLock { $0 }, false)
    }

    func testBlockingSaveRunsOffCooperativeExecutorAndAllowsConcurrentDiskReads() async throws {
        let workspace = try makeScratchWorkspace()
        let baseText = "# Lock Contention\n\nOriginal.\n"
        let siblingText = "# Sibling\n\nReadable during blocked save.\n"
        let fileURL = try writeUTF8(baseText, to: "locked.md", in: workspace)
        _ = try writeUTF8(siblingText, to: "sibling.md", in: workspace)

        let baseData = Data(baseText.utf8)
        let baseRev = DocumentRevisionHasher.sha256Hex(data: baseData)
        guard let decodedBase = SourceTextCodec.decode(baseData) else {
            return XCTFail("Failed to decode base text")
        }

        let entered = XCTestExpectation(description: "The disk save started")
        let releaseSave = DispatchSemaphore(value: 0)
        defer { releaseSave.signal() }

        let diskIO = MarkdownEditorDiskIO(stateURL: workspace.stateURL)
        let updatedText = "# Lock Contention\n\nSaved after lock wait.\n"

        let saveTask = Task {
            await diskIO.encodeAndSave(
                library: workspace.library,
                relativePath: "locked.md",
                expectedRevision: baseRev,
                editedText: updatedText,
                referenceEditorText: decodedBase.editorText,
                referenceRawData: baseData,
                referenceProfile: decodedBase.profile,
                maxBytes: MarkdownEditorSession.defaultMaxEditableBytes,
                saveAction: { library, path, expectedRevision, data, stateURL, reauthorize in
                    XCTAssertFalse(Thread.isMainThread)
                    pauseSave(entered: entered, until: releaseSave)
                    return try HumanMarkdownSaveService.save(
                        library: library,
                        path: path,
                        expectedRevision: expectedRevision,
                        data: data,
                        stateURL: stateURL,
                        reauthorize: reauthorize
                    )
                }
            )
        }

        guard await waitForSaveEntry(entered) else {
            saveTask.cancel()
            return
        }

        // While encodeAndSave is synchronously blocked on the dedicated save queue,
        // the SAME MarkdownEditorDiskIO actor must still serve concurrent reads immediately.
        let siblingRead = await diskIO.readRegularMarkdownFile(
            relativePath: "sibling.md",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        guard case .success(let siblingSnapshot) = siblingRead else {
            return XCTFail("Expected concurrent read on shared MarkdownEditorDiskIO to succeed, got \(siblingRead)")
        }
        XCTAssertEqual(siblingSnapshot.editorText, siblingText)

        releaseSave.signal()
        let saveResult = await saveTask.value
        guard case .saved(_, _, let savedEditorText, _, _) = saveResult else {
            return XCTFail("Expected blocked save to complete cleanly after lock release, got \(saveResult)")
        }
        XCTAssertEqual(savedEditorText, updatedText)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), updatedText)

        // Verify shared MiB formatting helper message remains consistent.
        let tooLargeMessage = MarkdownEditorOpenRejection
            .fileTooLarge(actualBytes: 3 * 1024 * 1024, limitBytes: 2 * 1024 * 1024)
            .userFacingMessage
        XCTAssertTrue(tooLargeMessage.contains("2 MiB"))
        XCTAssertTrue(tooLargeMessage.contains("3.00 MiB"))
    }

    // MARK: - 17. Permission Changes & Interrupted Atomic Save Recovery

    func testPermissionChangeDuringSavePreservesDraftAndAllowsRetryAfterRestore() async throws {
        try XCTSkipIf(Darwin.geteuid() == 0, "Root bypasses POSIX permission checks.")

        let workspace = try makeScratchWorkspace(prefix: "EditorSavePermissionChange")
        let initialText = "# Permissions\n\nOriginal paragraph.\n"
        let editedText = "# Permissions\n\nUnsaved edits kept across permission denial.\n"
        let fileURL = try writeUTF8(initialText, to: "notes/permissions.md", in: workspace)
        let parentDir = fileURL.deletingLastPathComponent()
        defer {
            _ = Darwin.chmod(parentDir.path, 0o755)
            _ = Darwin.chmod(fileURL.path, 0o644)
        }

        let loaded = try loadDocument(relativePath: "notes/permissions.md", in: workspace)
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )

        guard case .opened = await session.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected document to open")
        }

        session.updateText(editedText)
        session.updateSelection(EditorSelection(location: 20, length: 7))

        // Lock target file read-only (0o444) before save.
        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o444), 0)

        let deniedFileOutcome = await session.save()
        guard case .failed(let fileMessage) = deniedFileOutcome else {
            return XCTFail("Expected save to fail on 0o444 file, got \(deniedFileOutcome)")
        }
        XCTAssertTrue(fileMessage.lowercased().contains("permission"))
        XCTAssertTrue(fileMessage.contains("edits are still in the editor"))
        XCTAssertTrue(session.hasUnsavedChanges)
        XCTAssertEqual(session.text, editedText)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), initialText)

        let draftAfterFileDeny = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterFileDeny?.editedText, editedText)

        // Restore file permissions, then lock parent directory read-only (0o555).
        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o644), 0)
        XCTAssertEqual(Darwin.chmod(parentDir.path, 0o555), 0)

        let deniedDirOutcome = await session.save()
        guard case .failed(let dirMessage) = deniedDirOutcome else {
            return XCTFail("Expected save to fail on 0o555 parent directory, got \(deniedDirOutcome)")
        }
        XCTAssertTrue(dirMessage.lowercased().contains("permission"))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), initialText)

        // Restore parent directory permissions -> retry save commits cleanly and discards draft.
        XCTAssertEqual(Darwin.chmod(parentDir.path, 0o755), 0)
        guard case .saved(let writeResult) = await session.save() else {
            return XCTFail("Expected retry save after restoring permissions to succeed")
        }
        XCTAssertTrue(writeResult.applied)
        XCTAssertFalse(session.hasUnsavedChanges)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), editedText)

        _ = await session.flushDraft()
        await assertDraftMissing(loaded.id, in: workspace.draftStore)
    }

    func testInterruptedAtomicSaveWithInFlightEditPreservesOriginalFileAndRecoversDraftOnRelaunch() async throws {
        let workspace = try makeScratchWorkspace(prefix: "EditorInterruptedAtomicSave")
        let initialText = "# Recovery\n\nOriginal on disk.\n"
        let firstEdit = "# Recovery\n\nEdit before interrupted save.\n"
        let inFlightEdit = "# Recovery\n\nEdit before interrupted save.\nTyped while save was failing.\n"
        let fileURL = try writeUTF8(initialText, to: "notes/interrupted.md", in: workspace)
        let loaded = try loadDocument(relativePath: "notes/interrupted.md", in: workspace)

        let entered = XCTestExpectation(description: "The interrupted save started")
        let releaseInterruptedSave = DispatchSemaphore(value: 0)
        defer { releaseInterruptedSave.signal() }

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000,
            saveAction: { _, _, _, _, _, _ in
                pauseSave(entered: entered, until: releaseInterruptedSave)
                throw MCPWriteError.ioFailure(operation: "rename", errno: EIO)
            }
        )

        guard case .opened = await session.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected document to open")
        }

        session.updateText(firstEdit)
        let saveTask = Task { await session.save() }

        guard await waitForSaveEntry(entered) else {
            saveTask.cancel()
            return
        }

        // Type another edit and move selection while the failing save is still in flight.
        session.updateText(inFlightEdit)
        let expectedSelection = EditorSelection(location: 42, length: 5)
        session.updateSelection(expectedSelection)

        releaseInterruptedSave.signal()
        let outcome = await saveTask.value
        guard case .failed = outcome else {
            return XCTFail("Expected interrupted save to fail, got \(outcome)")
        }

        // Flush queued draft (mirroring quit/relaunch) and verify disk source is untouched.
        let flushed = await session.prepareForQuit()
        XCTAssertTrue(flushed)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), initialText)

        // Relaunch with a fresh EditorDraftStore and fresh MarkdownEditorSession using real saves.
        let relaunchedDraftStore = EditorDraftStore(stateURL: workspace.stateURL)
        let relaunchedSession = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: relaunchedDraftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let reloaded = try loadDocument(relativePath: "notes/interrupted.md", in: workspace)

        guard case .opened(_, _, let hasRecoverable) = await relaunchedSession.open(
            document: reloaded,
            in: workspace.library
        ) else {
            return XCTFail("Expected relaunched document to open")
        }
        XCTAssertTrue(hasRecoverable)

        let recoveryOutcome = await relaunchedSession.recoverDraft()
        XCTAssertEqual(recoveryOutcome, .recovered(hasConflict: false))
        XCTAssertEqual(relaunchedSession.text, inFlightEdit)
        XCTAssertEqual(relaunchedSession.selection, expectedSelection)
        XCTAssertTrue(relaunchedSession.hasUnsavedChanges)

        guard case .saved(let finalWrite) = await relaunchedSession.save() else {
            return XCTFail("Expected save after relaunch draft recovery to succeed")
        }
        XCTAssertTrue(finalWrite.applied)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), inFlightEdit)

        _ = await relaunchedSession.flushDraft()
        await assertDraftMissing(loaded.id, in: relaunchedDraftStore)
    }
}
