import Darwin
import Foundation
import NeonInkCore
@testable import NeonInkKit
import os
import XCTest

@MainActor
final class EditorDiskAuthorizationTests: XCTestCase {
    // MARK: - Scratch Workspace Helpers

    private struct Workspace {
        let rootURL: URL
        let stateURL: URL
        let libraryURL: URL
        let alternateLibraryURL: URL
        let outsideURL: URL
        let library: LibraryRecord
        let persistence: PersistenceStore
        let draftStore: EditorDraftStore
    }

    private func makeWorkspace(
        prefix: String = "EditorDiskAuthorizationTests",
        exclusions: [String] = LibraryRecord.defaultExclusions + ["private", "*.draft.md"]
    ) throws -> Workspace {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let appSupportURL = rootURL.appendingPathComponent("AppSupport", isDirectory: true)
        let libraryURL = rootURL.appendingPathComponent("Library", isDirectory: true)
        let alternateLibraryURL = rootURL.appendingPathComponent("AlternateLibrary", isDirectory: true)
        let outsideURL = rootURL.appendingPathComponent("OutsideSecret", isDirectory: true)

        try FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: alternateLibraryURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideURL, withIntermediateDirectories: true)

        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let stateURL = appSupportURL.appendingPathComponent("state.json", isDirectory: false)
        let library = LibraryRecord(
            displayName: "Personal Notes",
            rootPath: libraryURL.path,
            exclusions: exclusions
        )
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(
            AppStateSnapshot(
                libraries: [library],
                selectedSidebar: .library(library.id)
            )
        )
        let draftStore = EditorDraftStore(stateURL: stateURL)

        return Workspace(
            rootURL: rootURL,
            stateURL: stateURL,
            libraryURL: libraryURL,
            alternateLibraryURL: alternateLibraryURL,
            outsideURL: outsideURL,
            library: library,
            persistence: persistence,
            draftStore: draftStore
        )
    }

    /// A refused read must fail without offering the bytes it found for comparison.
    private func assertDiskVersionRefused(
        _ session: MarkdownEditorSession, comparing diskText: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let adopted = await session.useDiskVersion()
        XCTAssertFalse(adopted, file: file, line: line)
        if case .failed = session.saveState {} else {
            XCTFail("Expected a failed read, got \(session.saveState)", file: file, line: line)
        }
        XCTAssertEqual(session.conflict?.diskText, diskText, file: file, line: line)
    }

    @discardableResult
    private func writeBytes(
        _ data: Data,
        to relativePath: String,
        in rootURL: URL
    ) throws -> URL {
        let url = rootURL.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    @discardableResult
    private func writeUTF8(
        _ text: String,
        to relativePath: String,
        in rootURL: URL
    ) throws -> URL {
        try writeBytes(Data(text.utf8), to: relativePath, in: rootURL)
    }

    private func makeLoadedDocument(
        relativePath: String,
        in library: LibraryRecord,
        sourceText: String = "# Note\n\nBody.\n"
    ) -> LoadedDocument {
        let docID = DocumentID(libraryID: library.id, relativePath: relativePath)
        let fileURL = library.rootURL.appendingPathComponent(relativePath, isDirectory: false)
        let rawData = Data(sourceText.utf8)
        return LoadedDocument(
            id: docID,
            fileURL: fileURL,
            format: .markdown,
            fileSizeBytes: Int64(rawData.count),
            contentRevision: DocumentRevisionHasher.sha256Hex(data: rawData),
            sourceText: sourceText,
            isTruncatedExcerpt: false,
            parsedDocument: nil,
            outline: [],
            fallbackReason: nil,
            parseDiagnostics: []
        )
    }

    private func markAsPackageDirectory(_ url: URL, isPackage: Bool = true) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isPackage = isPackage
        try mutableURL.setResourceValues(values)
    }

    private func isCaseInsensitiveVolume(at directoryURL: URL) -> Bool {
        let fd = Darwin.open(directoryURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        return Darwin.fpathconf(fd, _PC_CASE_SENSITIVE) == 0
    }

    func testRecoveredDraftRequiresReviewOfEveryInterveningRevision() async throws {
        let workspace = try makeWorkspace()
        let id = DocumentID(libraryID: workspace.library.id, relativePath: "plan.md")
        let url = try writeUTF8("Original", to: id.relativePath, in: workspace.libraryURL)
        let first = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        let original = try await WorkspaceDocument.read(id, in: workspace.library)
        _ = await first.open(document: original.document, in: workspace.library)
        first.updateText("My draft")
        let closed = await first.close()
        XCTAssertTrue(closed)

        try Data("External".utf8).write(to: url, options: .atomic)
        let reopened = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        let current = try await WorkspaceDocument.read(id, in: workspace.library)
        _ = await reopened.open(document: current.document, in: workspace.library)
        let recovered = await reopened.recoverDraft()
        XCTAssertEqual(recovered, .recovered(hasConflict: true))
        XCTAssertEqual(reopened.conflict?.diskText, "External")
        let blocked = await reopened.save()
        XCTAssertEqual(blocked, .unavailable)

        let latest = Data("Another change".utf8)
        try latest.write(to: url, options: .atomic)
        let revision = DocumentRevisionHasher.sha256Hex(data: latest)
        let stale = await reopened.saveAfterConflictReview()
        XCTAssertEqual(stale, .conflict(currentDiskRevision: revision))
        XCTAssertEqual(try Data(contentsOf: url), latest)
        XCTAssertEqual(reopened.text, "My draft")
        XCTAssertEqual(reopened.conflict?.diskText, "Another change")

        guard case .saved(let result) = await reopened.saveAfterConflictReview() else {
            return XCTFail("Expected a save against the latest reviewed revision")
        }
        XCTAssertEqual(result.previousRevision, revision)
        XCTAssertEqual(try Data(contentsOf: url), Data("My draft".utf8))
        let settled = await reopened.close()
        XCTAssertTrue(settled)
    }

    // MARK: - 1. Removed / Unregistered Library

    func testOpenEditorRechecksPendingRemovalsBeforeSaving() async throws {
        let workspace = try makeWorkspace()
        let id = DocumentID(libraryID: workspace.library.id, relativePath: "plan.md")
        let url = try writeUTF8("Original", to: id.relativePath, in: workspace.libraryURL)
        let session = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        let original = try await WorkspaceDocument.read(id, in: workspace.library)
        _ = await session.open(document: original.document, in: workspace.library)
        session.updateText("My draft")

        for libraries: [LibraryRecord] in [[workspace.library], []] {
            var snapshot = AppStateSnapshot(libraries: libraries)
            snapshot.pendingLibraryRemovals = [id.libraryID]
            try JSONEncoder().encode(snapshot).write(to: workspace.stateURL, options: .atomic)
            XCTAssertEqual(workspace.persistence.loadResult(), libraries.isEmpty ? .loaded(snapshot) : .invalid)
            guard case .failed = await session.save() else { return XCTFail("Removal must block the save") }
            XCTAssertEqual(try Data(contentsOf: url), Data("Original".utf8))
            XCTAssertEqual(session.text, "My draft")
        }
        try workspace.persistence.save(AppStateSnapshot(libraries: [workspace.library]))
        guard case .saved = await session.save() else { return XCTFail("Expected a save after restoring registration") }
        XCTAssertEqual(try Data(contentsOf: url), Data("My draft".utf8))
        _ = await session.close()
    }

    func testRemovedLibraryBlocksUseDiskVersionRefreshAndReopenWithoutDiscardingDraft() async throws {
        let workspace = try makeWorkspace()
        let initialText = "# Plan\n\nInitial version.\n"
        _ = try writeUTF8(initialText, to: "notes/plan.md", in: workspace.libraryURL)
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: workspace.library.id, relativePath: "notes/plan.md"),
            in: workspace.library
        )

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let openResult = await session.open(document: loaded, in: workspace.library)
        guard case .opened = openResult else {
            return XCTFail("Expected initial open to succeed, got \(openResult)")
        }

        // Human edits locally and flushes draft.
        let humanDraftText = "# Plan\n\nUnsaved human draft.\n"
        session.updateText(humanDraftText)
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)

        // External write creates an active conflict.
        let externalText = "# Plan\n\nExternal disk version.\n"
        _ = try writeUTF8(externalText, to: "notes/plan.md", in: workspace.libraryURL)
        let refreshToConflict = await session.refreshFromDisk()
        guard case .conflictDetected = refreshToConflict else {
            return XCTFail("Expected conflict detection, got \(refreshToConflict)")
        }
        XCTAssertTrue(session.hasActiveConflict)

        // Remove the library from persisted state.json.
        try workspace.persistence.save(AppStateSnapshot(libraries: []))

        // Adopting disk version must fail closed and MUST NOT discard the user's draft or overwrite editor text.
        let adoptedDisk = await session.useDiskVersion()
        XCTAssertFalse(adoptedDisk)
        XCTAssertTrue(session.hasActiveConflict)
        XCTAssertEqual(session.text, humanDraftText)
        if case .failed = session.saveState {
            // Expected visible failure state.
        } else {
            XCTFail("Expected .failed save state after authorization failure, got \(session.saveState)")
        }
        let persistedDraft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(persistedDraft?.editedText, humanDraftText)

        // Refresh from disk must also fail closed and keep the draft intact.
        let failedRefresh = await session.refreshFromDisk()
        guard case .failed = failedRefresh else {
            return XCTFail("Expected refreshFromDisk to fail after library removal, got \(failedRefresh)")
        }
        XCTAssertEqual(session.text, humanDraftText)
        let draftAfterRefresh = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterRefresh?.editedText, humanDraftText)

        // Reopening in a fresh session must be rejected.
        let reopenSession = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore
        )
        let reopenResult = await reopenSession.open(document: loaded, in: workspace.library)
        guard case .rejected(.readFailed) = reopenResult else {
            return XCTFail("Expected reopen rejection after library removal, got \(reopenResult)")
        }
        XCTAssertFalse(reopenSession.isOpen)

        // Missing or corrupted state.json must also fail closed.
        try FileManager.default.removeItem(at: workspace.stateURL)
        let missingStateResult = await reopenSession.open(document: loaded, in: workspace.library)
        guard case .rejected(.readFailed) = missingStateResult else {
            return XCTFail("Expected rejection when state.json is missing, got \(missingStateResult)")
        }

        try Data("not valid json".utf8).write(to: workspace.stateURL, options: .atomic)
        let invalidStateResult = await reopenSession.open(document: loaded, in: workspace.library)
        guard case .rejected(.readFailed) = invalidStateResult else {
            return XCTFail("Expected rejection when state.json is invalid, got \(invalidStateResult)")
        }
    }

    // MARK: - 2. Reconnected Library Root (Stale vs Live Root Identity)

    func testReconnectedLibraryRootBlocksStaleUseDiskVersionRefreshAndConflictReadWithoutDiscardingDraft() async throws {
        let workspace = try makeWorkspace()
        _ = try writeUTF8("# Spec\n\nOriginal A.\n", to: "spec.md", in: workspace.libraryURL)
        _ = try writeUTF8("# Spec\n\nAlternate B.\n", to: "spec.md", in: workspace.alternateLibraryURL)

        let loadedA = try DocumentLoader.load(
            documentID: DocumentID(libraryID: workspace.library.id, relativePath: "spec.md"),
            in: workspace.library
        )

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        guard case .opened = await session.open(document: loadedA, in: workspace.library) else {
            return XCTFail("Expected initial open to succeed")
        }

        let humanDraft = "# Spec\n\nHuman draft on A.\n"
        session.updateText(humanDraft)
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)

        // External write on LibraryA puts the session into active conflict.
        _ = try writeUTF8("# Spec\n\nStale external edit on A.\n", to: "spec.md", in: workspace.libraryURL)
        guard case .conflictDetected = await session.refreshFromDisk() else {
            return XCTFail("Expected conflict on LibraryA")
        }

        // Reconnect the library ID in state.json to AlternateLibrary while session still holds stale LibraryRecord A.
        let reconnectedLibrary = LibraryRecord(
            id: workspace.library.id,
            displayName: workspace.library.displayName,
            rootPath: workspace.alternateLibraryURL.path,
            exclusions: workspace.library.exclusions
        )
        try workspace.persistence.save(
            AppStateSnapshot(
                libraries: [reconnectedLibrary],
                selectedSidebar: .library(reconnectedLibrary.id)
            )
        )

        // useDiskVersion must refuse to read stale LibraryA or silently adopt AlternateLibrary, and keep draft!
        await assertDiskVersionRefused(session, comparing: "# Spec\n\nStale external edit on A.\n")
        XCTAssertTrue(session.hasActiveConflict)
        XCTAssertEqual(session.text, humanDraft)
        let draftAfterFailedAdopt = await workspace.draftStore.loadDraft(for: loadedA.id)
        XCTAssertEqual(draftAfterFailedAdopt?.editedText, humanDraft)

        // refreshFromDisk with stale LibraryRecord must fail closed without discarding draft.
        let staleRefresh = await session.refreshFromDisk()
        guard case .failed = staleRefresh else {
            return XCTFail("Expected stale refresh to fail after reconnect, got \(staleRefresh)")
        }
        XCTAssertEqual(session.text, humanDraft)
        let draftAfterStaleRefresh = await workspace.draftStore.loadDraft(for: loadedA.id)
        XCTAssertEqual(draftAfterStaleRefresh?.editedText, humanDraft)

        // A direct disk read with the stale library must also fail closed.
        let diskIO = MarkdownEditorDiskIO(stateURL: workspace.stateURL)
        let staleRead = await diskIO.readRegularMarkdownFile(
            relativePath: "spec.md",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        guard case .failure(.readFailed) = staleRead else {
            return XCTFail("Expected stale library read to fail after reconnect, got \(staleRead)")
        }

        // Reopen with stale LibraryRecord must be rejected.
        let staleReopenSession = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore
        )
        guard case .rejected(.readFailed) = await staleReopenSession.open(document: loadedA, in: workspace.library) else {
            return XCTFail("Expected open with stale LibraryRecord to be rejected after reconnect")
        }

        // Fresh open using the newly reconnected LibraryRecord succeeds and reads AlternateLibrary.
        let loadedB = try DocumentLoader.load(
            documentID: DocumentID(libraryID: reconnectedLibrary.id, relativePath: "spec.md"),
            in: reconnectedLibrary
        )
        let freshOpen = await staleReopenSession.open(document: loadedB, in: reconnectedLibrary)
        guard case .opened = freshOpen else {
            return XCTFail("Expected fresh open with reconnected library to succeed, got \(freshOpen)")
        }
        XCTAssertEqual(staleReopenSession.text, "# Spec\n\nAlternate B.\n")
    }

    func testConflictReadAfterReconnectDuringSaveDoesNotOfferTheOtherFolder() async throws {
        let workspace = try makeWorkspace()
        let original = "# Spec\n\nOriginal A.\n"
        _ = try writeUTF8(original, to: "spec.md", in: workspace.libraryURL)
        _ = try writeUTF8("# Spec\n\nAlternate B.\n", to: "spec.md", in: workspace.alternateLibraryURL)
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: workspace.library.id, relativePath: "spec.md"),
            in: workspace.library
        )
        let reconnected = LibraryRecord(
            id: workspace.library.id,
            displayName: workspace.library.displayName,
            rootPath: workspace.alternateLibraryURL.path,
            exclusions: workspace.library.exclusions
        )
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            saveAction: { library, path, expectedRevision, _, stateURL, _ in
                // Reconnect after authorization, just before the save reports its conflict.
                try PersistenceStore(fileURL: stateURL).save(
                    AppStateSnapshot(libraries: [reconnected], selectedSidebar: .library(reconnected.id))
                )
                throw DocumentWriteError.conflict(
                    DocumentWriteConflict(
                        libraryID: library.id, path: path, reason: .changedBeforeCommit,
                        expectedRevision: expectedRevision, currentRevision: expectedRevision
                    )
                )
            }
        )
        guard case .opened = await session.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected initial open to succeed")
        }
        let humanDraft = "# Spec\n\nHuman draft on A.\n"
        session.updateText(humanDraft)

        let outcome = await session.save()
        XCTAssertEqual(outcome, .conflict(currentDiskRevision: loaded.contentRevision))
        if case .failed = session.saveState {} else {
            XCTFail("Expected a failed conflict read, got \(session.saveState)")
        }
        XCTAssertNil(session.conflict)
        XCTAssertEqual(session.text, humanDraft)
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)
        let draft = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draft?.editedText, humanDraft)
    }

    // MARK: - 3. Missing Root & Symlinked Root

    func testMissingRootAndSymlinkedRootRejectReadsWithoutDiscardingDraft() async throws {
        let workspace = try makeWorkspace()
        _ = try writeUTF8("# Root Test\n\nInitial.\n", to: "doc.md", in: workspace.libraryURL)
        _ = try writeUTF8("# Outside\n\nSecret outside content.\n", to: "doc.md", in: workspace.outsideURL)
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: workspace.library.id, relativePath: "doc.md"),
            in: workspace.library
        )

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        guard case .opened = await session.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected initial open to succeed")
        }

        let humanDraft = "# Root Test\n\nKeep this draft.\n"
        session.updateText(humanDraft)
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)

        _ = try writeUTF8("# Root Test\n\nExternal v2.\n", to: "doc.md", in: workspace.libraryURL)
        guard case .conflictDetected = await session.refreshFromDisk() else {
            return XCTFail("Expected conflict before root removal")
        }

        // 1. Move library root away so root is missing on disk.
        let movedAsideURL = workspace.rootURL.appendingPathComponent("MovedAsideLibrary", isDirectory: true)
        try FileManager.default.moveItem(at: workspace.libraryURL, to: movedAsideURL)

        await assertDiskVersionRefused(session, comparing: "# Root Test\n\nExternal v2.\n")
        XCTAssertEqual(session.text, humanDraft)
        let draftAfterMissingRoot = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterMissingRoot?.editedText, humanDraft)

        guard case .failed = await session.refreshFromDisk() else {
            return XCTFail("Expected refreshFromDisk to fail when root is missing")
        }

        let reopenSession = MarkdownEditorSession(stateURL: workspace.stateURL, draftStore: workspace.draftStore)
        guard case .rejected(.readFailed) = await reopenSession.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected open to fail when root is missing")
        }

        // 2. Replace missing root path with a symlink pointing to OutsideSecret.
        try FileManager.default.createSymbolicLink(
            at: workspace.libraryURL,
            withDestinationURL: workspace.outsideURL
        )

        await assertDiskVersionRefused(session, comparing: "# Root Test\n\nExternal v2.\n")
        XCTAssertEqual(session.text, humanDraft)
        XCTAssertNotEqual(session.text, "# Outside\n\nSecret outside content.\n")
        let draftAfterSymlinkRoot = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterSymlinkRoot?.editedText, humanDraft)

        guard case .rejected(.readFailed) = await reopenSession.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected symlinked root to be rejected on open")
        }
    }

    // MARK: - 4. macOS Package Directories (UTI Extension & Finder Bundle Bit)

    func testPackageDirectoriesUTIAndFinderBundleBitRejectedWithoutDiscardingDraft() async throws {
        let workspace = try makeWorkspace()
        _ = try writeUTF8("# Bundle Note\n", to: "Archive.bundle/note.md", in: workspace.libraryURL)
        _ = try writeUTF8("# RTFD Note\n", to: "Spec.rtfd/note.md", in: workspace.libraryURL)
        _ = try writeUTF8("# Custom Package Note\n", to: "CustomPkg/note.md", in: workspace.libraryURL)
        try markAsPackageDirectory(workspace.libraryURL.appendingPathComponent("CustomPkg", isDirectory: true))

        // UTI package ancestors are rejected even during static path validation.
        if case .failure(.excludedPath("Archive.bundle/note.md")) =
            MarkdownEditorDiskIO.validateRelativeMarkdownPath("Archive.bundle/note.md") {
            // Expected
        } else {
            XCTFail("Expected .excludedPath for Archive.bundle/note.md")
        }

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )

        for packagePath in ["Archive.bundle/note.md", "Spec.rtfd/note.md", "CustomPkg/note.md"] {
            let forged = makeLoadedDocument(relativePath: packagePath, in: workspace.library)
            let result = await session.open(document: forged, in: workspace.library)
            XCTAssertEqual(result, .rejected(.excludedPath(packagePath)), "Expected package path \(packagePath) to be rejected")
            XCTAssertFalse(session.isOpen)
        }

        // Open a normal directory, enter conflict, then mark that directory with Finder's package bit.
        let dynamicDir = workspace.libraryURL.appendingPathComponent("EditableFolder", isDirectory: true)
        _ = try writeUTF8("# Editable\n\nV1.\n", to: "EditableFolder/doc.md", in: workspace.libraryURL)
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: workspace.library.id, relativePath: "EditableFolder/doc.md"),
            in: workspace.library
        )

        guard case .opened = await session.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected EditableFolder/doc.md to open")
        }
        let humanDraft = "# Editable\n\nHuman draft inside folder.\n"
        session.updateText(humanDraft)
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)

        _ = try writeUTF8("# Editable\n\nExternal v2.\n", to: "EditableFolder/doc.md", in: workspace.libraryURL)
        guard case .conflictDetected = await session.refreshFromDisk() else {
            return XCTFail("Expected conflict detection")
        }

        try markAsPackageDirectory(dynamicDir, isPackage: true)
        defer { try? markAsPackageDirectory(dynamicDir, isPackage: false) }

        // useDiskVersion and refreshFromDisk must fail closed and preserve the draft.
        let adoptedDisk = await session.useDiskVersion()
        XCTAssertFalse(adoptedDisk)
        XCTAssertEqual(session.text, humanDraft)
        let draftAfterUseDisk = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterUseDisk?.editedText, humanDraft)

        guard case .failed = await session.refreshFromDisk() else {
            return XCTFail("Expected refreshFromDisk to fail after folder became a macOS package")
        }
        let draftAfterRefresh = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterRefresh?.editedText, humanDraft)
    }

    // MARK: - 5. Exclusions (Initial, Hidden, Mid-Session Live Update & Case-Insensitive)

    func testExclusionsAndLiveExclusionUpdateBlockReadsWithoutDiscardingDraft() async throws {
        let workspace = try makeWorkspace()
        _ = try writeUTF8("# Private\n", to: "private/secret.md", in: workspace.libraryURL)
        _ = try writeUTF8("# Hidden\n", to: ".hidden.md", in: workspace.libraryURL)
        _ = try writeUTF8("# Draft Glob\n", to: "notes/plan.draft.md", in: workspace.libraryURL)
        _ = try writeUTF8("# Live Doc\n\nV1.\n", to: "docs/plan.md", in: workspace.libraryURL)

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )

        for excludedPath in ["private/secret.md", ".hidden.md", "notes/plan.draft.md"] {
            let forged = makeLoadedDocument(relativePath: excludedPath, in: workspace.library)
            let result = await session.open(document: forged, in: workspace.library)
            XCTAssertEqual(result, .rejected(.excludedPath(excludedPath)))
        }

        // Open docs/plan.md, edit, and enter conflict.
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: workspace.library.id, relativePath: "docs/plan.md"),
            in: workspace.library
        )
        guard case .opened = await session.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected docs/plan.md to open")
        }

        let humanDraft = "# Live Doc\n\nUnsaved human draft.\n"
        session.updateText(humanDraft)
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)

        _ = try writeUTF8("# Live Doc\n\nExternal v2.\n", to: "docs/plan.md", in: workspace.libraryURL)
        guard case .conflictDetected = await session.refreshFromDisk() else {
            return XCTFail("Expected conflict on docs/plan.md")
        }

        // Update persisted state.json exclusions mid-session (using upper-case variant on case-insensitive APFS).
        let updatedExclusion = isCaseInsensitiveVolume(at: workspace.libraryURL) ? "DOCS" : "docs"
        var updatedLibrary = workspace.library
        updatedLibrary.exclusions.append(updatedExclusion)
        try workspace.persistence.save(
            AppStateSnapshot(
                libraries: [updatedLibrary],
                selectedSidebar: .library(updatedLibrary.id)
            )
        )

        // useDiskVersion must fail closed and preserve the draft!
        let adoptedDisk = await session.useDiskVersion()
        XCTAssertFalse(adoptedDisk)
        XCTAssertTrue(session.hasActiveConflict)
        XCTAssertEqual(session.text, humanDraft)
        let draftAfterUseDisk = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterUseDisk?.editedText, humanDraft)

        // refreshFromDisk must also fail closed and preserve the draft!
        guard case .failed = await session.refreshFromDisk() else {
            return XCTFail("Expected refreshFromDisk to fail after live exclusion update")
        }
        let draftAfterRefresh = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterRefresh?.editedText, humanDraft)
    }

    // MARK: - 6. Symlink Traversal, Non-Regular Files & Non-Markdown Files

    func testSymlinksNonRegularAndNonMarkdownFilesRejectedDuringOpenAndConflict() async throws {
        let workspace = try makeWorkspace()
        let outsideFile = try writeUTF8("# Outside\nSecret.\n", to: "secret.md", in: workspace.outsideURL)
        _ = try writeUTF8("# Normal\n\nV1.\n", to: "notes/normal.md", in: workspace.libraryURL)
        _ = try writeUTF8("<html><body>Report</body></html>\n", to: "report.html", in: workspace.libraryURL)
        _ = try writeUTF8("plain text\n", to: "notes/plain.txt", in: workspace.libraryURL)

        let dirNamedMD = workspace.libraryURL.appendingPathComponent("folder.md", isDirectory: true)
        try FileManager.default.createDirectory(at: dirNamedMD, withIntermediateDirectories: true)

        let leafLink = workspace.libraryURL.appendingPathComponent("notes/leaf-link.md", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: leafLink, withDestinationURL: outsideFile)

        let dirLink = workspace.libraryURL.appendingPathComponent("linked-dir", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: workspace.outsideURL)

        let diskIO = MarkdownEditorDiskIO(stateURL: workspace.stateURL)

        let leafLinkResult = await diskIO.readRegularMarkdownFile(
            relativePath: "notes/leaf-link.md",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        XCTAssertEqual(leafLinkResult, .failure(.symlinkOrNonRegularFile))

        let dirLinkResult = await diskIO.readRegularMarkdownFile(
            relativePath: "linked-dir/secret.md",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        XCTAssertEqual(dirLinkResult, .failure(.symlinkOrNonRegularFile))

        let dirLeafResult = await diskIO.readRegularMarkdownFile(
            relativePath: "folder.md",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        XCTAssertEqual(dirLeafResult, .failure(.symlinkOrNonRegularFile))

        let htmlResult = await diskIO.readRegularMarkdownFile(
            relativePath: "report.html",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        XCTAssertEqual(htmlResult, .failure(.unsupportedFormat(.html)))

        let txtResult = await diskIO.readRegularMarkdownFile(
            relativePath: "notes/plain.txt",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        guard case .failure(.invalidPath) = txtResult else {
            return XCTFail("Expected .invalidPath for .txt file, got \(txtResult)")
        }

        let traversalResult = await diskIO.readRegularMarkdownFile(
            relativePath: "../OutsideSecret/secret.md",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        guard case .failure(.invalidPath) = traversalResult else {
            return XCTFail("Expected .invalidPath for traversal path, got \(traversalResult)")
        }

        // Open notes/normal.md, enter conflict, then swap it on disk for a symlink to OutsideSecret.
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: workspace.library.id, relativePath: "notes/normal.md"),
            in: workspace.library
        )
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        guard case .opened = await session.open(document: loaded, in: workspace.library) else {
            return XCTFail("Expected notes/normal.md to open")
        }

        let humanDraft = "# Normal\n\nHuman draft.\n"
        session.updateText(humanDraft)
        let flushed = await session.flushDraft()
        XCTAssertTrue(flushed)

        let normalURL = workspace.libraryURL.appendingPathComponent("notes/normal.md", isDirectory: false)
        _ = try writeUTF8("# Normal\n\nExternal v2.\n", to: "notes/normal.md", in: workspace.libraryURL)
        guard case .conflictDetected = await session.refreshFromDisk() else {
            return XCTFail("Expected conflict on notes/normal.md")
        }

        try FileManager.default.removeItem(at: normalURL)
        try FileManager.default.createSymbolicLink(at: normalURL, withDestinationURL: outsideFile)

        // useDiskVersion must refuse the symlink and keep the user's draft intact.
        await assertDiskVersionRefused(session, comparing: "# Normal\n\nExternal v2.\n")
        XCTAssertEqual(session.text, humanDraft)
        let draftAfterUseDisk = await workspace.draftStore.loadDraft(for: loaded.id)
        XCTAssertEqual(draftAfterUseDisk?.editedText, humanDraft)
    }

    // MARK: - 7. Private Library (No MCP Grant), Byte Fidelity & Canonical Filename

    func testPrivateLibraryIndependentOfMCPGrantsPreservesExactBytesAndCanonicalPath() async throws {
        let workspace = try makeWorkspace()
        let caseInsensitive = isCaseInsensitiveVolume(at: workspace.libraryURL)

        var exactBytes = Data(SourceTextCodec.utf8BOM)
        exactBytes.append(Data("# Migration\r\nLine LF\nLine CR\rNo trailing newline".utf8))
        _ = try writeBytes(exactBytes, to: "Plans/Migration.md", in: workspace.libraryURL)

        let cafeNFDPath = "Plans/Cafe\u{0301}.md"
        let cafeNFCPath = "Plans/Caf\u{00E9}.md"
        let cafeBytes = Data("# Caf\u{00E9}\r\nEspresso.\r\n".utf8)
        _ = try writeBytes(cafeBytes, to: cafeNFDPath, in: workspace.libraryURL)

        // Confirm MCP access is completely off (private library).
        let accessStore = MCPAccessStore(stateURL: workspace.stateURL)
        XCTAssertEqual(try accessStore.accessLevel(for: workspace.library.id), .off)

        let diskIO = MarkdownEditorDiskIO(stateURL: workspace.stateURL)

        // Case-variant read on case-insensitive volume returns exact bytes, profile, identity, and canonical path.
        let migrationLookup = caseInsensitive ? "plans/migration.md" : "Plans/Migration.md"
        let migrationRead = await diskIO.readRegularMarkdownFile(
            relativePath: migrationLookup,
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        guard case .success(let snapshot) = migrationRead else {
            return XCTFail("Expected private library read to succeed, got \(migrationRead)")
        }

        XCTAssertEqual(snapshot.rawData, exactBytes)
        XCTAssertEqual(snapshot.revision, DocumentRevisionHasher.sha256Hex(data: exactBytes))
        XCTAssertEqual(snapshot.canonicalRelativePath, "Plans/Migration.md")
        XCTAssertTrue(snapshot.encodingProfile.hasUTF8BOM)
        XCTAssertTrue(snapshot.encodingProfile.hasMixedLineEndings)
        XCTAssertFalse(snapshot.encodingProfile.hasTrailingNewline)
        XCTAssertNotNil(snapshot.filesystemIdentity)
        XCTAssertNotNil(snapshot.modifiedAt)

        // Unicode NFC/NFD variant read returns canonical NFC relative path and exact on-disk bytes.
        let cafeLookup = caseInsensitive ? "plans/caf\u{00E9}.md" : cafeNFDPath
        let coreRead = try HumanMarkdownReadService.read(
            library: workspace.library,
            path: cafeLookup,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes,
            stateURL: workspace.stateURL
        )
        XCTAssertEqual(coreRead.data, cafeBytes)
        XCTAssertEqual(Array(coreRead.canonicalRelativePath.utf8), Array(cafeNFCPath.utf8))
        XCTAssertEqual(coreRead.onDiskFileName.precomposedStringWithCanonicalMapping, "Caf\u{00E9}.md")

        // Also works when MCP access is readOnly (independent of MCP grants).
        try accessStore.setAccessLevel(.readOnly, for: workspace.library.id)
        let readOnlyCheck = await diskIO.readRegularMarkdownFile(
            relativePath: "Plans/Migration.md",
            in: workspace.library,
            maxBytes: MarkdownEditorSession.defaultMaxEditableBytes
        )
        guard case .success(let readOnlySnapshot) = readOnlyCheck else {
            return XCTFail("Expected read to succeed independent of MCP readOnly grant, got \(readOnlyCheck)")
        }
        XCTAssertEqual(readOnlySnapshot.rawData, exactBytes)
    }

    // MARK: - 8. Mid-Read Reauthorization Changes Fail Closed

    func testMidReadUnregisterReconnectAndExclusionChangesFailClosed() throws {
        let workspace = try makeWorkspace()
        _ = try writeUTF8("# Dynamic\n\nBody.\n", to: "docs/note.md", in: workspace.libraryURL)
        let lib = workspace.library
        let altLib = LibraryRecord(
            id: lib.id,
            displayName: lib.displayName,
            rootPath: workspace.alternateLibraryURL.path,
            exclusions: lib.exclusions
        )

        // 1. Unregistered between pre-read and post-read reauthorization.
        let unregisterCalls = OSAllocatedUnfairLock(initialState: 0)
        XCTAssertThrowsError(
            try HumanMarkdownReadService.read(
                library: lib,
                path: "docs/note.md",
                maxBytes: MarkdownEditorSession.defaultMaxEditableBytes,
                reauthorize: {
                    let count = unregisterCalls.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if count >= 2 {
                        throw MCPWriteError.libraryUnavailable(libraryID: lib.id)
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .libraryUnavailable(libraryID: lib.id))
        }

        // 2. Reconnected between pre-read and post-read reauthorization.
        let reconnectCalls = OSAllocatedUnfairLock(initialState: 0)
        XCTAssertThrowsError(
            try HumanMarkdownReadService.read(
                library: lib,
                path: "docs/note.md",
                maxBytes: MarkdownEditorSession.defaultMaxEditableBytes,
                reauthorize: {
                    let count = reconnectCalls.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    return count >= 2 ? altLib : lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .rootIdentityChanged(libraryID: lib.id))
        }

        // 3. Excluded between pre-read and post-read reauthorization.
        let excludeCalls = OSAllocatedUnfairLock(initialState: 0)
        XCTAssertThrowsError(
            try HumanMarkdownReadService.read(
                library: lib,
                path: "docs/note.md",
                maxBytes: MarkdownEditorSession.defaultMaxEditableBytes,
                reauthorize: {
                    let count = excludeCalls.withLock { value -> Int in
                        value += 1
                        return value
                    }
                    if count >= 2 {
                        var excluded = lib
                        excluded.exclusions.append("docs")
                        return excluded
                    }
                    return lib
                }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: "docs/note.md"))
        }
    }
}
