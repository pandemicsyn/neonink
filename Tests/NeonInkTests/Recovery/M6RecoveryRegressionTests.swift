import Darwin
import Foundation
@testable import NeonInkCore
@testable import NeonInkRendering
import os
import SQLite3
import XCTest

/// Damages the original inode, so handles that are already open see the invalid bytes.
private func overwriteInPlace(_ database: URL) throws {
    let handle = try FileHandle(forUpdating: database)
    defer { try? handle.close() }
    try handle.truncate(atOffset: 0)
    try handle.write(contentsOf: Data(repeating: 0x3C, count: 4096))
    try handle.synchronize()
}

final class M6RecoveryRegressionTests: XCTestCase {
    private func makeWorkspace(prefix: String = "M6Recovery") throws -> URL {
        try makeAutoCleaningTempDirectory(prefix: prefix)
    }

    private func fileMode(of url: URL) throws -> mode_t {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st.st_mode & 0o777
    }

    // MARK: - 1. Search Index Schema & FTS5 Shadow Corruption Preserves Source & Unrelated Stores

    func testOpeningPartialOrEmptyCacheSignalsThatARebuildIsRequired() throws {
        let workspace = try makeWorkspace()
        for table in ["content_fts", "links", "documents", "link_candidates"] {
            let url = workspace.appendingPathComponent(table + ".sqlite")
            _ = try SearchIndex(databaseURL: url)
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
            let dropped = sqlite3_exec(handle, "DROP TABLE \(table)", nil, nil, nil)
            sqlite3_close(handle)
            XCTAssertEqual(dropped, SQLITE_OK)
            let reopened = try SearchIndex(databaseURL: url)
            XCTAssertTrue(reopened.didRecoverFromCorruption, table)
        }
        let empty = workspace.appendingPathComponent("truncated.sqlite")
        try Data().write(to: empty)
        XCTAssertTrue(try SearchIndex(databaseURL: empty).didRecoverFromCorruption)
    }

    func testSearchCacheRecoveryRefusesSymlinkAndLeavesTargetUntouched() throws {
        // An empty target would hide a truncation, so repeat with real text.
        for text in ["", "# Notes\n\nKeep this text.\n"] {
            let workspace = try makeWorkspace()
            let target = try writeUTF8(text, to: "Notes.md", in: workspace)
            let cache = workspace.appendingPathComponent("search.sqlite")
            try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: target)
            func assertUntouched(line: UInt = #line) throws {
                XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: cache.path), target.path, line: line)
                XCTAssertEqual(try Data(contentsOf: target), Data(text.utf8), line: line)
            }
            XCTAssertThrowsError(try SearchIndex(databaseURL: cache))
            try assertUntouched()
            try SearchIndex.deleteDatabase(at: cache)
            try assertUntouched()
        }
    }

    /// Alters a closed, current index in a way SQLite's own check and the version check both accept.
    private func alterSchema(of database: URL, _ sql: String, line: UInt = #line) throws {
        XCTAssertFalse(try SearchIndex(databaseURL: database).didRecoverFromCorruption, "The index must start healthy.", line: line)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &connection), SQLITE_OK, line: line)
        defer { sqlite3_close(connection) }
        func value(_ pragma: String) -> String? {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(connection, "PRAGMA " + pragma, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
            return String(cString: text)
        }
        let version = try XCTUnwrap(value("user_version"), line: line)
        XCTAssertNotEqual(version, "0", line: line)
        XCTAssertEqual(sqlite3_exec(connection, sql, nil, nil, nil), SQLITE_OK, line: line)
        XCTAssertEqual(value("quick_check"), "ok", line: line)
        XCTAssertEqual(value("user_version"), version, line: line)
    }

    func testSearchIndexRecoversFromDamagedSchemaAndMissingFTS5ShadowTableWithoutTouchingLibrariesOrLocalState() async throws {
        let workspace = try makeWorkspace(prefix: "SearchSchemaCorruption")
        let libRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let sourceContent = "# Migration Plan\n\nContains schemarecoverytoken and links to [Notes](notes.md).\n"
        let notesContent = "# Notes\n\nSupporting details.\n"
        let planURL = try writeUTF8(sourceContent, to: "plan.md", in: libRoot)
        let notesURL = try writeUTF8(notesContent, to: "notes.md", in: libRoot)

        let library = LibraryRecord(displayName: "RecoveryLib", rootPath: libRoot.path)
        let stateURL = appSupport.appendingPathComponent("state.json", isDirectory: false)
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(AppStateSnapshot(libraries: [library]))
        let stateBytesBefore = try Data(contentsOf: stateURL)

        let draftStore = EditorDraftStore(stateURL: stateURL)
        let draftDocID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        _ = try await draftStore.save(
            EditorDraft(
                documentID: draftDocID,
                baseRawData: Data(sourceContent.utf8),
                editedText: sourceContent + "\nUnsaved local draft.\n",
                version: 1
            )
        )
        let draftFileURL = draftStore.draftFileURL(for: draftDocID)
        let draftBytesBefore = try Data(contentsOf: draftFileURL)

        let dbURL = persistence.searchDatabaseURL

        // Subcase A: A regular table with the right columns passes every SELECT. Only the
        // full-text integrity check notices that it cannot be searched.
        try alterSchema(of: dbURL, "DROP TABLE content_fts; CREATE TABLE content_fts(title, headings, body);")

        let recoveredFromShadow = try SearchIndex(databaseURL: dbURL)
        XCTAssertTrue(recoveredFromShadow.didRecoverFromCorruption)
        let shadowIntegrityOK = try await recoveredFromShadow.integrityCheck()
        XCTAssertTrue(shadowIntegrityOK)
        _ = try await recoveredFromShadow.rebuild(libraries: [library])
        let shadowHits = try await recoveredFromShadow.search("schemarecoverytoken", in: [library])
        XCTAssertEqual(shadowHits.map(\.relativePath), ["plan.md"])

        // Subcase B: `documents` loses one column that only the column check reads.
        try SearchIndex.deleteDatabase(at: dbURL)
        try alterSchema(of: dbURL, "ALTER TABLE documents DROP COLUMN excerpt_source_revision;")

        let recoveredFromSchema = try SearchIndex(databaseURL: dbURL)
        XCTAssertTrue(recoveredFromSchema.didRecoverFromCorruption)
        let schemaIntegrityOK = try await recoveredFromSchema.integrityCheck()
        XCTAssertTrue(schemaIntegrityOK)
        _ = try await recoveredFromSchema.rebuild(libraries: [library])
        let schemaHits = try await recoveredFromSchema.search("schemarecoverytoken", in: [library])
        XCTAssertEqual(schemaHits.map(\.relativePath), ["plan.md"])
        let backlinks = try await recoveredFromSchema.backlinks(libraryID: library.id, relativePath: "notes.md", in: [library])
        XCTAssertEqual(backlinks.map(\.relativePath), ["plan.md"])

        // Source files, state.json, and unrelated local drafts stay completely untouched.
        XCTAssertEqual(try String(contentsOf: planURL, encoding: .utf8), sourceContent)
        XCTAssertEqual(try String(contentsOf: notesURL, encoding: .utf8), notesContent)
        XCTAssertEqual(try Data(contentsOf: stateURL), stateBytesBefore)
        XCTAssertEqual(try Data(contentsOf: draftFileURL), draftBytesBefore)
    }

    // MARK: - 2. Mid-Session Search Corruption Never Silently Serves Empty/Partial Index

    @MainActor
    func testCorruptionDuringQueuedSyncBlocksQueriesThroughInterruptedRetry() async throws {
        let workspace = try makeWorkspace()
        let root = workspace.appendingPathComponent("Library")
        let library = LibraryRecord(displayName: "Guides", rootPath: root.path)
        let database = workspace.appendingPathComponent("State/search.sqlite")
        let coordinator = SearchIndexCoordinator(databaseURL: database)
        try writeUTF8("[Guide](guide.md)", to: "index.md", in: root)
        try writeUTF8("searchneedle", to: "guide.md", in: root)

        // Queue an update after the rebuild commits, then damage its live database
        // before the coordinator can drain that work.
        await coordinator.setHooks(onRebuildDidScanDisk: {
            do {
                try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true)
                try overwriteInPlace(database)
            } catch {
                XCTFail("Unable to set up corruption during drain: \(error)")
            }

            await coordinator.setHooks(onRebuildDidStart: {
                // A quit in the gap between unlink and recreation also requires a full rebuild.
                XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
                XCTAssertTrue((try? SearchIndex(databaseURL: database).didRecoverFromCorruption) == true)
                do {
                    _ = try await coordinator.searchWithSnippets("searchneedle", in: [library])
                    XCTFail("An empty replacement cache must stay unavailable during retry.")
                } catch {
                    XCTAssertEqual(error as? SearchDatabaseError, .recoveryRequired)
                }
                withUnsafeCurrentTask { $0?.cancel() }
            })
        })

        let interrupted = Task { try await coordinator.rebuild(libraries: [library]) }
        do {
            _ = try await interrupted.value
            XCTFail("Expected the retry to be cancelled.")
        } catch is CancellationError {}
        await coordinator.setHooks()
        do {
            _ = try await coordinator.backlinks(libraryID: library.id, relativePath: "guide.md", in: [library])
            XCTFail("A cancelled retry must leave backlinks unavailable.")
        } catch {
            XCTAssertEqual(error as? SearchDatabaseError, .recoveryRequired)
        }

        try await verifyRecoveryOnRelaunch(database, library: library, retryWith: coordinator)
    }

    @MainActor
    func testCorruptionRecoveryGatePersistsAcrossRelaunchUntilRebuild() async throws {
        let workspace = try makeWorkspace()
        let root = workspace.appendingPathComponent("Library")
        let library = LibraryRecord(displayName: "Guides", rootPath: root.path)
        let database = workspace.appendingPathComponent("search.sqlite")
        try writeUTF8("[Guide](guide.md)", to: "index.md", in: root)
        try writeUTF8("searchneedle", to: "guide.md", in: root)
        try Data(repeating: 0x3C, count: 4096).write(to: database)
        do {
            let recovered = SearchIndexCoordinator(databaseURL: database)
            let (_, didRecover) = try await recovered.openIndex()
            XCTAssertTrue(didRecover)
        }
        try await verifyRecoveryOnRelaunch(database, library: library)
    }

    @MainActor
    private func verifyRecoveryOnRelaunch(
        _ database: URL, library: LibraryRecord, retryWith original: SearchIndexCoordinator? = nil
    ) async throws {
        let relaunched = SearchIndexCoordinator(databaseURL: database)
        let (_, needsRebuild) = try await relaunched.openIndex()
        XCTAssertTrue(needsRebuild)
        do {
            _ = try await relaunched.searchWithSnippets("searchneedle", in: [library])
            XCTFail("Relaunch must keep incomplete search results hidden.")
        } catch {
            XCTAssertEqual(error as? SearchDatabaseError, .recoveryRequired)
        }
        do {
            _ = try await relaunched.backlinks(libraryID: library.id, relativePath: "guide.md", in: [library])
            XCTFail("Relaunch must keep incomplete backlinks hidden.")
        } catch {
            XCTAssertEqual(error as? SearchDatabaseError, .recoveryRequired)
        }

        let retry = original ?? relaunched
        _ = try await retry.rebuild(libraries: [library])
        let reopened = SearchIndexCoordinator(databaseURL: database)
        let (_, didRecover) = try await reopened.openIndex()
        XCTAssertFalse(didRecover)
        for coordinator in [retry, reopened] {
            let hits = try await coordinator.searchWithSnippets("searchneedle", in: [library])
            let links = try await coordinator.backlinks(libraryID: library.id, relativePath: "guide.md", in: [library])
            XCTAssertEqual(hits.map(\.result.documentID.relativePath), ["guide.md"])
            XCTAssertEqual(links.map(\.relativePath), ["index.md"])
        }
    }

    @MainActor
    func testMidSessionCorruptionSignalsRecoveryUntilRebuildAndAutoRecoversInSessionController() async throws {
        let workspace = try makeWorkspace(prefix: "MidSessionSearchCorruption")
        let alphaRoot = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let betaRoot = workspace.appendingPathComponent("Beta", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)

        _ = try writeUTF8("# Hub\n\nReferences [Target](target.md).\n", to: "hub.md", in: alphaRoot)
        _ = try writeUTF8("# Target\n\nContains midsessionalphatoken.\n", to: "target.md", in: alphaRoot)
        _ = try writeUTF8("# Beta\n\nContains midsessionbetatoken.\n", to: "beta.md", in: betaRoot)

        let alphaLib = LibraryRecord(displayName: "Alpha", rootPath: alphaRoot.path)
        let betaLib = LibraryRecord(displayName: "Beta", rootPath: betaRoot.path)
        let libraries = [alphaLib, betaLib]
        let targetDocID = DocumentID(libraryID: alphaLib.id, relativePath: "target.md")

        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)
        _ = try await coordinator.rebuild(libraries: libraries)

        let baselineHits = try await coordinator.searchWithSnippets("midsessionalphatoken", in: libraries)
        XCTAssertEqual(baselineHits.map(\.result.documentID), [targetDocID])

        // Corrupt search.sqlite in-place while coordinator already holds a live open handle.
        try overwriteInPlace(dbURL)

        // First search fails with corruption and invalidates the broken handle.
        do {
            _ = try await coordinator.searchWithSnippets("midsessionalphatoken", in: libraries)
            XCTFail("Expected corruption error on first query after in-place corruption.")
        } catch let error as SearchDatabaseError {
            XCTAssertTrue(error.isCorruption)
        }
        let brokenIndex = await coordinator.currentIndex()
        XCTAssertNil(brokenIndex)

        // Second search reopens & wipes the corrupt DB, and MUST still throw recoveryRequired
        // instead of silently returning [] against an empty recreated database!
        do {
            _ = try await coordinator.searchWithSnippets("midsessionalphatoken", in: libraries)
            XCTFail("Expected recoveryRequired error before rebuild completes.")
        } catch {
            XCTAssertEqual(error as? SearchDatabaseError, .recoveryRequired)
        }

        // Backlinks and incremental single-file sync must also refuse to silently run on the
        // wiped empty DB until a full rebuild completes.
        do {
            _ = try await coordinator.backlinks(libraryID: alphaLib.id, relativePath: "target.md", in: libraries)
            XCTFail("Expected recoveryRequired error on backlinks before rebuild.")
        } catch {
            XCTAssertEqual(error as? SearchDatabaseError, .recoveryRequired)
        }

        do {
            let singleFileRec = LibraryReconciliation(
                libraryID: alphaLib.id,
                modified: [targetDocID]
            )
            try await coordinator.enqueueSync(for: alphaLib, reconciliation: singleFileRec, forceFullSync: false)
            XCTFail("Expected recoveryRequired error on incremental sync before rebuild.")
        } catch {
            XCTAssertEqual(error as? SearchDatabaseError, .recoveryRequired)
        }

        let awaitsRebuild = await coordinator.awaitsRecoveryRebuild
        XCTAssertTrue(awaitsRebuild)

        // Now wire SearchSessionController with onCorruptionDetected (matching AppStore) and run a search.
        let session = SearchSessionController(coordinator: coordinator)
        var rebuildTask: Task<Void, Never>?
        var postRebuildSearchTask: Task<Void, Never>?
        var postRebuildBacklinksTask: Task<Void, Never>?

        session.onCorruptionDetected = { [weak session] in
            guard let session else { return }
            rebuildTask = session.rebuildSearchIndex(
                libraries: libraries,
                hasActiveDocument: { true },
                hasSearchQuery: { true },
                onSettledRefresh: {
                    postRebuildSearchTask = session.executeSearch(
                        query: "midsessionbetatoken",
                        scope: .allLibraries,
                        libraries: libraries,
                        offlineLibraryIDs: [],
                        modifiedDatesByDocumentID: [:]
                    )
                    postRebuildBacklinksTask = session.refreshBacklinks(
                        for: targetDocID,
                        libraries: libraries,
                        offlineLibraryIDs: [],
                        currentDocumentProvider: { targetDocID }
                    )
                }
            )
        }

        let triggerTask = session.executeSearch(
            query: "midsessionbetatoken",
            scope: .allLibraries,
            libraries: libraries,
            offlineLibraryIDs: [],
            modifiedDatesByDocumentID: [:]
        )
        await triggerTask?.value
        XCTAssertNotNil(rebuildTask, "Corruption during search should trigger automatic recovery rebuild.")
        await rebuildTask?.value
        await postRebuildSearchTask?.value
        await postRebuildBacklinksTask?.value

        XCTAssertFalse(session.isRebuildingSearchIndex)
        XCTAssertEqual(session.activeRebuildRequests, 0)
        XCTAssertEqual(
            session.searchState.results.map(\.documentID),
            [DocumentID(libraryID: betaLib.id, relativePath: "beta.md")]
        )
        if case .loaded(let rows) = session.backlinksState {
            XCTAssertEqual(rows.map(\.sourceRelativePath), ["hub.md"])
        } else {
            XCTFail("Expected loaded backlinks after automatic recovery, got \(session.backlinksState)")
        }
    }

    // MARK: - 3. Mermaid Cache Corruption End-to-End Recovery & Degraded Cache Root

    @MainActor
    func testMermaidServiceRecoversFromCorruptTruncatedAndOversizedDiskCacheEntriesAndReadOnlyCacheDir() async throws {
        let workspace = try makeWorkspace(prefix: "MermaidCacheRecovery")
        let cacheDir = workspace.appendingPathComponent("Caches/Mermaid", isDirectory: true)
        let config = MermaidSnapshotConfiguration(maxDiskEntries: 8, maxDiskBytes: 256 * 1024)
        let req = MermaidSnapshotRequest(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2.0)

        let renderer1 = ControllableMermaidRenderer()
        let service1 = MermaidSnapshotService(renderer: renderer1, cacheDirectoryURL: cacheDir, configuration: config)
        guard case .snapshot(let healthySnap, let firstFromCache) = await service1.snapshot(for: req) else {
            return XCTFail("Expected initial Mermaid render to succeed")
        }
        XCTAssertFalse(firstFromCache)
        let key = service1.cacheKey(for: req)
        let cacheFile = cacheDir.appendingPathComponent("\(key.digest).mermaid", isDirectory: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))

        // Corrupt the on-disk entry with a truncated header, then request from a fresh service.
        try Data("NIMCtruncated".utf8).write(to: cacheFile, options: .atomic)
        let renderer2 = ControllableMermaidRenderer()
        let service2 = MermaidSnapshotService(renderer: renderer2, cacheDirectoryURL: cacheDir, configuration: config)
        guard case .snapshot(let recoveredFromTruncated, let fromCache2) = await service2.snapshot(for: req) else {
            return XCTFail("Expected Mermaid service to re-render after truncated cache entry")
        }
        XCTAssertFalse(fromCache2)
        XCTAssertEqual(recoveredFromTruncated.pngData, healthySnap.pngData)
        let count2 = await renderer2.recordedStarts().count
        XCTAssertEqual(count2, 1)
        XCTAssertEqual(try fileMode(of: cacheFile), 0o600)

        // Fresh service immediately gets a persistent disk cache hit from the healed file.
        let renderer3 = ControllableMermaidRenderer()
        let service3 = MermaidSnapshotService(renderer: renderer3, cacheDirectoryURL: cacheDir, configuration: config)
        guard case .snapshot(_, let fromCache3) = await service3.snapshot(for: req) else {
            return XCTFail("Expected healed disk cache hit")
        }
        XCTAssertTrue(fromCache3)
        let count3 = await renderer3.recordedStarts().count
        XCTAssertEqual(count3, 0)

        // A valid record one byte over the budget is a miss, and is neither kept nor written back.
        let recordBytes = try Data(contentsOf: cacheFile).count
        let tightRenderer = ControllableMermaidRenderer()
        let tightService = MermaidSnapshotService(
            renderer: tightRenderer, cacheDirectoryURL: cacheDir,
            configuration: MermaidSnapshotConfiguration(maxDiskEntries: 8, maxDiskBytes: recordBytes - 1)
        )
        guard case .snapshot(_, let fromTightCache) = await tightService.snapshot(for: req) else {
            return XCTFail("Expected a render when the cached record is over budget")
        }
        XCTAssertFalse(fromTightCache)
        let tightCount = await tightRenderer.recordedStarts().count
        XCTAssertEqual(tightCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))

        // Replace cache file with an oversized file exceeding maxDiskBytes -> evicts and re-renders.
        try Data(repeating: 0x42, count: config.maxDiskBytes + 1024).write(to: cacheFile, options: .atomic)
        let renderer4 = ControllableMermaidRenderer()
        let service4 = MermaidSnapshotService(renderer: renderer4, cacheDirectoryURL: cacheDir, configuration: config)
        guard case .snapshot(let recoveredFromOversized, let fromCache4) = await service4.snapshot(for: req) else {
            return XCTFail("Expected Mermaid service to recover from oversized cache entry")
        }
        XCTAssertFalse(fromCache4)
        XCTAssertEqual(recoveredFromOversized.pngData, healthySnap.pngData)
        XCTAssertLessThanOrEqual(try Data(contentsOf: cacheFile).count, config.maxDiskBytes)

        // Corrupt cache root (regular file at cacheDir path) degrades cleanly to in-memory rendering.
        let fileAsDir = workspace.appendingPathComponent("CorruptCacheRoot", isDirectory: false)
        try Data("not-a-directory".utf8).write(to: fileAsDir)
        let renderer5 = ControllableMermaidRenderer()
        let degradedService = MermaidSnapshotService(renderer: renderer5, cacheDirectoryURL: fileAsDir, configuration: config)
        guard case .snapshot(_, let fromCache5) = await degradedService.snapshot(for: req) else {
            return XCTFail("Expected render to succeed even when cache root is corrupted")
        }
        XCTAssertFalse(fromCache5)
        guard case .snapshot(_, let fromMemory5) = await degradedService.snapshot(for: req) else {
            return XCTFail("Expected memory cache hit when disk cache root is unavailable")
        }
        XCTAssertTrue(fromMemory5)
        let count5 = await renderer5.recordedStarts().count
        XCTAssertEqual(count5, 1)
    }

    @MainActor
    func testMermaidRendersOnceWhenTheCacheFolderIsReadOnly() async throws {
        try XCTSkipIf(Darwin.geteuid() == 0, "Root bypasses POSIX permission checks.")
        let cacheDir = try makeWorkspace(prefix: "MermaidReadOnlyCache").appendingPathComponent("Mermaid", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: false)
        XCTAssertEqual(Darwin.chmod(cacheDir.path, 0o555), 0)
        defer { _ = Darwin.chmod(cacheDir.path, 0o755) }

        let renderer = ControllableMermaidRenderer()
        let service = MermaidSnapshotService(renderer: renderer, cacheDirectoryURL: cacheDir)
        let request = MermaidSnapshotRequest(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2.0)
        for expectedFromCache in [false, true] {
            guard case .snapshot(_, let fromCache) = await service.snapshot(for: request) else {
                return XCTFail("Expected a diagram without a writable cache")
            }
            XCTAssertEqual(fromCache, expectedFromCache)
        }
        let starts = await renderer.recordedStarts().count
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheDir.path), [])
    }

    // MARK: - 4. Permission Changes Before & During Markdown Saves (Human & MCP)

    func testSaveCannotUndoOwnerOnlyPermissionsAppliedDuringStaging() throws {
        let workspace = try makeWorkspace()
        let root = workspace.appendingPathComponent("Library")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let original = Data("# Rollout".utf8)
        let file = try writeUTF8("# Rollout", to: "plan.md", in: root)
        let stateURL = workspace.appendingPathComponent("state.json")
        let revision = DocumentRevisionHasher.sha256Hex(data: original)
        let updated = Data("# Private rollout".utf8)
        XCTAssertEqual(Darwin.chmod(file.path, 0o644), 0)
        XCTAssertThrowsError(try HumanMarkdownSaveService.saveInternal(
            library: library, path: "plan.md", expectedRevision: revision, data: updated,
            stateURL: stateURL, limits: .default,
            hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                guard Darwin.chmod(file.path, 0o600) == 0 else { throw POSIXError(.EACCES) }
            }), reauthorize: { library }
        )) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "permissions_changed", errno: ESTALE))
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertEqual(try fileMode(of: file), 0o600)
        XCTAssertEqual(try allEntries(in: root), ["plan.md"])
        _ = try HumanMarkdownSaveService.save(
            library: library, path: "plan.md", expectedRevision: revision, data: updated,
            stateURL: stateURL, reauthorize: { library }
        )
        XCTAssertEqual(try Data(contentsOf: file), updated)
        XCTAssertEqual(try fileMode(of: file), 0o600)
    }

    func testPermissionChangesBeforeAndDuringMarkdownSaveFailClosedCleanTempAndAllowRetry() throws {
        try XCTSkipIf(Darwin.geteuid() == 0, "Root bypasses POSIX permission checks.")

        let workspace = try makeWorkspace(prefix: "MarkdownSavePermissions")
        let libRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let stateURL = workspace.appendingPathComponent("AppSupport/state.json", isDirectory: false)

        let library = LibraryRecord(displayName: "Notes", rootPath: libRoot.path)
        let initialText = "# Plan\n\n## Rollout\nInitial step.\n"
        let initialData = Data(initialText.utf8)
        let initialRev = DocumentRevisionHasher.sha256Hex(data: initialData)
        let fileURL = try writeUTF8(initialText, to: "notes/plan.md", in: libRoot)
        let parentDir = fileURL.deletingLastPathComponent()

        defer {
            _ = Darwin.chmod(parentDir.path, 0o755)
            _ = Darwin.chmod(fileURL.path, 0o644)
        }

        // Case A: File is already read-only (0o444) before save -> fails fast BEFORE staging temp file.
        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o444), 0)
        let stagedWhileReadOnly = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: library,
                path: "notes/plan.md",
                expectedRevision: initialRev,
                data: Data("# Plan\n\n## Rollout\nBlocked edit.\n".utf8),
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    stagedWhileReadOnly.withLock { $0 = true }
                }),
                reauthorize: { library }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "access", errno: EACCES))
        }
        XCTAssertFalse(stagedWhileReadOnly.withLock { $0 }, "Must fail before creating a staged temp file on a 0o444 file.")
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)
        XCTAssertEqual(try fileMode(of: fileURL), 0o444)
        XCTAssertEqual(try allEntries(in: libRoot), ["notes", "notes/plan.md"])

        // MCP write to the same read-only 0o444 file also fails closed without overwriting.
        let outline = try MCPReadService.outline(library: library, path: "notes/plan.md")
        let rolloutID = try XCTUnwrap(outline.sections.first { $0.title == "Rollout" }?.sectionID)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: library,
                path: "notes/plan.md",
                expectedRevision: initialRev,
                content: "## Rollout\nBlocked MCP edit.\n",
                sectionID: rolloutID,
                preview: false,
                stateURL: stateURL,
                resolveSection: MCPReadService.sectionRange(in:sectionID:),
                reauthorize: { library }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "access", errno: EACCES))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)

        // With the folder read-only too, staging first would fail with temp_create instead.
        XCTAssertEqual(Darwin.chmod(parentDir.path, 0o555), 0)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: library,
                path: "notes/plan.md",
                expectedRevision: initialRev,
                data: Data("# Plan\n\n## Rollout\nBlocked edit in a read-only folder.\n".utf8),
                stateURL: stateURL,
                reauthorize: { library }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "access", errno: EACCES))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)
        XCTAssertEqual(Darwin.chmod(parentDir.path, 0o755), 0)

        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o644), 0)

        // Case B: File becomes read-only (0o444) MID-SAVE during staging -> aborts before rename & cleans temp file.
        let sawTempBeforeChmod = OSAllocatedUnfairLock(initialState: false)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: library,
                path: "notes/plan.md",
                expectedRevision: initialRev,
                data: Data("# Plan\n\n## Rollout\nMid-save chmod 0444.\n".utf8),
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    let entries = try FileManager.default.subpathsOfDirectory(atPath: libRoot.path)
                    if entries.contains(where: { $0.contains(".neonink-tmp-") }) {
                        sawTempBeforeChmod.withLock { $0 = true }
                    }
                    guard Darwin.chmod(fileURL.path, 0o444) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }),
                reauthorize: { library }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "access", errno: EACCES))
        }
        XCTAssertTrue(sawTempBeforeChmod.withLock { $0 })
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)
        XCTAssertEqual(try fileMode(of: fileURL), 0o444)
        XCTAssertEqual(try allEntries(in: libRoot), ["notes", "notes/plan.md"])

        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o644), 0)

        // Case C: File becomes unreadable (0o000) MID-SAVE during staging -> aborts & cleans temp file.
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: library,
                path: "notes/plan.md",
                expectedRevision: initialRev,
                data: Data("# Plan\n\n## Rollout\nMid-save chmod 0000.\n".utf8),
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(afterTempFileWriteBeforeSync: {
                    guard Darwin.chmod(fileURL.path, 0o000) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }),
                reauthorize: { library }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "openat", errno: EACCES))
        }
        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o644), 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)
        XCTAssertEqual(try allEntries(in: libRoot), ["notes", "notes/plan.md"])

        // Case D: Parent directory becomes non-writable (0o555) BEFORE save -> fails at temp_create.
        XCTAssertEqual(Darwin.chmod(parentDir.path, 0o555), 0)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.save(
                library: library,
                path: "notes/plan.md",
                expectedRevision: initialRev,
                data: Data("# Plan\n\n## Rollout\nRead-only dir.\n".utf8),
                stateURL: stateURL,
                reauthorize: { library }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "temp_create", errno: EACCES))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)
        XCTAssertEqual(try allEntries(in: libRoot), ["notes", "notes/plan.md"])

        // Case E: Parent directory becomes non-writable (0o555) MID-SAVE right before rename -> fails at rename, original intact.
        XCTAssertEqual(Darwin.chmod(parentDir.path, 0o755), 0)
        XCTAssertThrowsError(
            try HumanMarkdownSaveService.saveInternal(
                library: library,
                path: "notes/plan.md",
                expectedRevision: initialRev,
                data: Data("# Plan\n\n## Rollout\nMid-save read-only dir.\n".utf8),
                stateURL: stateURL,
                limits: .default,
                hooks: MCPWriteHooks(beforeAtomicRename: {
                    guard Darwin.chmod(parentDir.path, 0o555) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }),
                reauthorize: { library }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .ioFailure(operation: "rename", errno: EACCES))
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)

        // Restore parent dir permissions -> clean any unremovable temp left while dir was 0o555 and verify retry succeeds immediately (lock released).
        XCTAssertEqual(Darwin.chmod(parentDir.path, 0o755), 0)
        for entry in try FileManager.default.contentsOfDirectory(atPath: parentDir.path) where entry.hasPrefix(".neonink-tmp-") {
            try FileManager.default.removeItem(at: parentDir.appendingPathComponent(entry))
        }

        let recoveredData = Data("# Plan\n\n## Rollout\nRecovered after restoring permissions.\n".utf8)
        let saved = try HumanMarkdownSaveService.save(
            library: library,
            path: "notes/plan.md",
            expectedRevision: initialRev,
            data: recoveredData,
            stateURL: stateURL,
            reauthorize: { library }
        )
        XCTAssertTrue(saved.applied)
        XCTAssertEqual(try Data(contentsOf: fileURL), recoveredData)
        XCTAssertEqual(try allEntries(in: libRoot), ["notes", "notes/plan.md"])
    }
}
