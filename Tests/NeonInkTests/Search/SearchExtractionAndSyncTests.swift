import CryptoKit
import Foundation
import Testing
import NeonInkCore

struct SearchExtractionAndSyncTests {
    // MARK: - Synthetic Fixture Helpers

    private struct DirectoryEntrySnapshot: Equatable {
        let isDirectory: Bool
        let size: Int64
        let sha256Hex: String?
    }

    private func withTempWorkspace(_ test: (URL) async throws -> Void) async throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkSearch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await test(workspace)
    }

    @discardableResult
    private func writeUTF8(_ content: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url, options: .atomic)
        return url
    }

    private func makeItem(relativePath: String, in library: LibraryRecord) -> DocumentItem {
        let id = DocumentID(libraryID: library.id, relativePath: relativePath)
        let name = id.fileName
        let stem = (name as NSString).deletingPathExtension
        return DocumentItem(
            id: id,
            title: stem.isEmpty ? name : stem,
            fileName: name,
            relativePath: relativePath,
            directoryPath: id.directoryPath,
            format: id.format,
            fileSize: 0,
            modifiedAt: nil
        )
    }

    private func snapshotDirectoryInventory(at root: URL) throws -> [String: DirectoryEntrySnapshot] {
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: root)
        let rootCount = canonicalRoot.pathComponents.count
        var inventory: [String: DirectoryEntrySnapshot] = [:]

        guard let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            return [:]
        }

        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let relPath = url.standardizedFileURL.pathComponents.dropFirst(rootCount).joined(separator: "/")
            guard !relPath.isEmpty else { continue }

            if values.isSymbolicLink == true {
                let dest = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
                let digest = SHA256.hash(data: Data(dest.utf8)).map { String(format: "%02x", $0) }.joined()
                inventory[relPath] = DirectoryEntrySnapshot(isDirectory: false, size: Int64(dest.utf8.count), sha256Hex: "symlink:\(digest)")
                enumerator.skipDescendants()
                continue
            }

            if values.isDirectory == true {
                inventory[relPath] = DirectoryEntrySnapshot(isDirectory: true, size: 0, sha256Hex: nil)
            } else {
                let data = try Data(contentsOf: url)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                inventory[relPath] = DirectoryEntrySnapshot(isDirectory: false, size: Int64(data.count), sha256Hex: digest)
            }
        }

        return inventory
    }

    // MARK: - Markdown Extraction & Link Resolution

    @Test func extractsMarkdownTitleHeadingsBodyAndLibraryLinks() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
            let outsideRoot = workspace.appendingPathComponent("Outside", isDirectory: true)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)

            let outsideSecret = try writeUTF8("# Outside Secret\n", to: "secret.md", in: outsideRoot)
            _ = try writeUTF8("# Target Guide\n", to: "guide.md", in: libRoot)
            _ = try writeUTF8("# Implicit Note\n", to: "notes/implicit.md", in: libRoot)
            _ = try writeUTF8("# Spaced Doc\n", to: "notes/My Notes.md", in: libRoot)
            _ = try writeUTF8("<html><title>Bench</title><body><p>OK</p></body></html>", to: "reports/bench.html", in: libRoot)
            _ = try writeUTF8("# Excluded Draft\n", to: "drafts/hidden.md", in: libRoot)

            let escapeSymlink = libRoot.appendingPathComponent("escape.md")
            try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideSecret)

            let planSource = """
            # Migration Plan

            Read the [Main Guide](../guide.md#rollback) and [Benchmark Report](/reports/bench.html).
            Also check [Implicit](./implicit), [Spaced](My%20Notes.md), and [Ref Link][ref-guide].
            Ignore [Self](plan.md#top), [Anchor](#steps), [Web](https://example.com), [Missing](missing.md),
            [Traversal](../../Outside/secret.md), [Symlink](../escape.md), [Excluded](../drafts/hidden.md),
            and ![Diagram](../guide.md).

            ## Rollback [Steps](../reports/bench.html)

            | Stage | Owner |
            | --- | --- |
            | Canary | Platform |

            ```markdown
            [Fake Link In Code](../guide.md)
            let snippet = "indexed-code-token"
            ```

            > Quoted note with `inline-code-token`.

            [ref-guide]: ../guide.md
            """
            _ = try writeUTF8(planSource, to: "notes/plan.md", in: libRoot)

            let library = LibraryRecord(
                displayName: "Docs",
                rootPath: libRoot.path,
                exclusions: LibraryRecord.defaultExclusions + ["drafts"]
            )
            let item = makeItem(relativePath: "notes/plan.md", in: library)

            let record = SearchRecord.make(
                item: item,
                library: library,
                revision: "rev-42",
                source: planSource
            )

            #expect(record.libraryID == library.id)
            #expect(record.relativePath == "notes/plan.md")
            #expect(record.revision == "rev-42")
            #expect(record.title == "Migration Plan")
            #expect(record.headings == ["Migration Plan", "Rollback Steps"])
            #expect(record.body.contains("Canary Platform"))
            #expect(record.body.contains("indexed-code-token"))
            #expect(record.body.contains("inline-code-token"))
            #expect(record.body.contains("Diagram"))
            #expect(record.outboundLinks == [
                "guide.md",
                "reports/bench.html",
                "notes/implicit.md",
                "notes/My Notes.md"
            ])

            // Fallback to filename stem when no H1 heading exists.
            let noH1Source = "## Subsection Only\n\nPlain body paragraph."
            _ = try writeUTF8(noH1Source, to: "notes/plain-note.md", in: libRoot)
            let noH1Record = SearchRecord.make(
                item: makeItem(relativePath: "notes/plain-note.md", in: library),
                library: library,
                revision: "rev-1",
                source: noH1Source
            )
            #expect(noH1Record.title == "plain-note")
            #expect(noH1Record.headings == ["Subsection Only"])
            #expect(noH1Record.body == "Plain body paragraph.")
        }
    }

    // MARK: - Script-Free HTML Extraction & Link Resolution

    @Test func extractsScriptFreeHTMLTextHeadingsEntitiesAndLinks() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("Reports", isDirectory: true)
            let outsideRoot = workspace.appendingPathComponent("Outside", isDirectory: true)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)

            _ = try writeUTF8("# Outside\n", to: "outside.md", in: outsideRoot)
            _ = try writeUTF8("# Migration Plan\n", to: "plans/migration.md", in: libRoot)
            _ = try writeUTF8("<html><body><p>Summary</p></body></html>", to: "reports/summary.html", in: libRoot)
            _ = try writeUTF8("# Excluded\n", to: "archive/old.md", in: libRoot)

            let htmlSource = """
            <!DOCTYPE html>
            <html lang="en">
            <head>
              <meta charset="utf-8">
              <title>Q2 Latency &amp; Memory Report</title>
              <link rel="stylesheet" href="../plans/migration.md">
              <style>
                .css-secret-token { color: red; }
              </style>
              <script>
                const scriptSecretToken = "never-index-js";
                const fakeAnchor = '<a href="../plans/migration.md">fake</a>';
                if (1 < 2 && 3 > 2) { console.log("ok"); }
              </script>
              <script src="app.js" />
            </head>
            <body>
              <!-- commentSecretToken <a href="../plans/migration.md">commented</a> -->
              <svg><title>Icon Title Must Not Win</title></svg>
              <h1>Latency &amp; Throughput</h1>
              <p>Read <a title="a > b" data-href="../archive/old.md" href="../plans/migration.md#rollback">Migration Plan</a>
                 and <a href="./summary.html">Summary</a>,
                 not <a href="https://example.com">Web</a>,
                 not <a href="javascript:alert(1)">JS</a>,
                 not <a href="../../Outside/outside.md">Escape</a>,
                 not <a href="../archive/old.md">Excluded</a>,
                 not <a href="bench.html#top">Self</a>.</p>
              <h2>Memory&#x20;Breakdown</h2>
              <table>
                <tr><th>Metric</th><th>Value</th></tr>
                <tr><td>RSS</td><td>42&nbsp;MiB &amp;lt; 64&#32;MiB</td></tr>
              </table>
              <p>Compare 1 < 2 safely.</p>
              <template>
                <p>templateSecretToken</p>
                <a href="../plans/migration.md">template-link</a>
              </template>
              <SCRIPT type="module">unclosedScriptSecretToken()
            """
            _ = try writeUTF8(htmlSource, to: "reports/bench.html", in: libRoot)

            let library = LibraryRecord(
                displayName: "Reports",
                rootPath: libRoot.path,
                exclusions: LibraryRecord.defaultExclusions + ["archive"]
            )
            let item = makeItem(relativePath: "reports/bench.html", in: library)

            let record = SearchRecord.make(
                item: item,
                library: library,
                revision: "html-v1",
                source: htmlSource
            )

            #expect(record.title == "Q2 Latency & Memory Report")
            #expect(record.headings == ["Latency & Throughput", "Memory Breakdown"])
            #expect(record.body.contains("Migration Plan"))
            #expect(record.body.contains("Metric Value"))
            #expect(record.body.contains("RSS 42 MiB &lt; 64 MiB"))
            #expect(record.body.contains("Compare 1 < 2 safely."))
            #expect(!record.body.contains("css-secret-token"))
            #expect(!record.body.contains("scriptSecretToken"))
            #expect(!record.body.contains("never-index-js"))
            #expect(!record.body.contains("commentSecretToken"))
            #expect(!record.body.contains("templateSecretToken"))
            #expect(!record.body.contains("unclosedScriptSecretToken"))
            #expect(record.outboundLinks == ["plans/migration.md", "reports/summary.html"])

            // HTML without <title> falls back to first <h1>, then filename stem.
            let h1OnlyHTML = "<html><body><h1>Headline Fallback</h1><p>Body text</p></body></html>"
            _ = try writeUTF8(h1OnlyHTML, to: "reports/h1only.html", in: libRoot)
            let h1Record = SearchRecord.make(
                item: makeItem(relativePath: "reports/h1only.html", in: library),
                library: library,
                revision: "1",
                source: h1OnlyHTML
            )
            #expect(h1Record.title == "Headline Fallback")

            let untitledHTML = "<html><body><p>Just prose</p></body></html>"
            _ = try writeUTF8(untitledHTML, to: "reports/plain-report.html", in: libRoot)
            let plainRecord = SearchRecord.make(
                item: makeItem(relativePath: "reports/plain-report.html", in: library),
                library: library,
                revision: "1",
                source: untitledHTML
            )
            #expect(plainRecord.title == "plain-report")

            // Adversarial malformed HTML terminates cleanly.
            let malformed = "<a href=\"unclosed <!-- <<<>>> <script>unclosed"
            let malformedRecord = SearchRecord.make(
                item: makeItem(relativePath: "reports/plain-report.html", in: library),
                library: library,
                revision: "2",
                source: malformed
            )
            #expect(malformedRecord.title == "plain-report")

            // Attribute quoting variants, links inside headings, and scripts inside headings.
            let variantHTML = """
            <html>
            <head><title>Variants</title>
            <body>
              <h1>Head <script>hiddenInHeading()</script> Line</h1>
              <h2>See <a HREF = '../plans/migration.md'>Migration</a> and <a href=./summary.html>Summary</a></h2>
            </body>
            </html>
            """
            let variantRecord = SearchRecord.make(
                item: makeItem(relativePath: "reports/bench.html", in: library),
                library: library,
                revision: "3",
                source: variantHTML
            )
            #expect(variantRecord.title == "Variants")
            #expect(variantRecord.headings == ["Head Line", "See Migration and Summary"])
            #expect(variantRecord.outboundLinks == ["plans/migration.md", "reports/summary.html"])
        }
    }

    // MARK: - Incremental Updates, Exclusions, Deletions & Zero Library Writes

    @Test func incrementalSyncHandlesUpdatesReplacementsExclusionsDeletionsAndZeroWrites() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("WorkspaceLib", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("app-support/search.sqlite", isDirectory: false)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

            _ = try writeUTF8("# Alpha Plan\n\nSee [Target](./target.md) for details.\n", to: "alpha.md", in: libRoot)
            _ = try writeUTF8("# Target Spec\n\nOriginal target body.\n", to: "target.md", in: libRoot)
            _ = try writeUTF8("# Secondary Spec\n\nSecond target body.\n", to: "secondary.md", in: libRoot)
            _ = try writeUTF8("<html><title>Report</title><body><p>Benchmark telemetry <a href=\"target.md\">Target</a></p></body></html>", to: "report.html", in: libRoot)
            _ = try writeUTF8("# Draft Note\n\nSecret draft phrase.\n", to: "drafts/scratch.md", in: libRoot)
            _ = try writeUTF8("# Node Module\n\nIgnored vendor phrase.\n", to: "node_modules/pkg/readme.md", in: libRoot)

            var library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
            let inventoryBeforeSync = try snapshotDirectoryInventory(at: libRoot)

            let index = try SearchIndex(databaseURL: dbURL)
            let firstSync = try await index.syncLibrary(library)
            #expect(firstSync.indexedCount == 5)
            #expect(firstSync.unchangedCount == 0)
            #expect(firstSync.deletedCount == 0)
            #expect(firstSync.totalIndexedInLibrary == 5)

            // Verify zero writes inside user library folder.
            #expect(try snapshotDirectoryInventory(at: libRoot) == inventoryBeforeSync)

            // Default exclusions skipped node_modules.
            #expect(try await index.search("vendor phrase", allowedLibraryIDs: [library.id]).isEmpty)
            // Backlinks to target.md come from both alpha.md and report.html.
            let targetBacklinks = try await index.backlinks(
                libraryID: library.id,
                relativePath: "target.md",
                allowedLibraryIDs: [library.id]
            )
            #expect(targetBacklinks.map(\.relativePath) == ["alpha.md", "report.html"])

            // Second sync with no changes skips all files.
            let noopSync = try await index.syncLibrary(library)
            #expect(noopSync.indexedCount == 0)
            #expect(noopSync.unchangedCount == 5)
            #expect(noopSync.deletedCount == 0)

            // Edit alpha.md to replace its content and point to secondary.md instead of target.md.
            _ = try writeUTF8("# Alpha Revised\n\nUpdated narrative pointing to [Secondary](./secondary.md).\n", to: "alpha.md", in: libRoot)
            let singleUpdated = try await index.syncDocument(relativePath: "alpha.md", in: library)
            #expect(singleUpdated == true)
            let singleNoop = try await index.syncDocument(relativePath: "alpha.md", in: library)
            #expect(singleNoop == false)

            #expect(try await index.search("Alpha Plan", allowedLibraryIDs: [library.id]).isEmpty)
            #expect(try await index.search("Updated narrative", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["alpha.md"])
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "target.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["report.html"])
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "secondary.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["alpha.md"])

            // Exclude drafts/ and delete report.html from disk.
            library.exclusions.append("drafts")
            try FileManager.default.removeItem(at: libRoot.appendingPathComponent("report.html"))

            let afterDeleteAndExclude = try await index.syncLibrary(library)
            #expect(afterDeleteAndExclude.indexedCount == 0)
            #expect(afterDeleteAndExclude.unchangedCount == 3)
            #expect(afterDeleteAndExclude.deletedCount == 2)
            #expect(afterDeleteAndExclude.totalIndexedInLibrary == 3)

            #expect(try await index.search("Secret draft phrase", allowedLibraryIDs: [library.id]).isEmpty)
            #expect(try await index.search("Benchmark telemetry", allowedLibraryIDs: [library.id]).isEmpty)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "target.md", allowedLibraryIDs: [library.id]).isEmpty)
        }
    }

    // MARK: - Library Isolation & Connected Library Scoping

    @Test func scopesSearchAndBacklinksByAllowedAndConnectedLibraries() async throws {
        try await withTempWorkspace { workspace in
            let libARoot = workspace.appendingPathComponent("LibA", isDirectory: true)
            let libBRoot = workspace.appendingPathComponent("LibB", isDirectory: true)
            let libCRoot = workspace.appendingPathComponent("LibC", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("db/search.sqlite", isDirectory: false)

            try FileManager.default.createDirectory(at: libARoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: libBRoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: libCRoot, withIntermediateDirectories: true)

            _ = try writeUTF8("# Shared Topic\n\nAlpha [Target](target.md).\n", to: "note.md", in: libARoot)
            _ = try writeUTF8("# Target\n", to: "target.md", in: libARoot)

            _ = try writeUTF8("# Shared Topic\n\nBeta [Target](target.md).\n", to: "note.md", in: libBRoot)
            _ = try writeUTF8("# Target\n", to: "target.md", in: libBRoot)

            _ = try writeUTF8("# Shared Topic\n\nGamma [Target](target.md).\n", to: "note.md", in: libCRoot)
            _ = try writeUTF8("# Target\n", to: "target.md", in: libCRoot)

            let libA = LibraryRecord(displayName: "A", rootPath: libARoot.path)
            let libB = LibraryRecord(displayName: "B", rootPath: libBRoot.path)
            let libC = LibraryRecord(displayName: "C", rootPath: libCRoot.path)
            let libraries = [libA, libB, libC]

            let index = try SearchIndex(databaseURL: dbURL)
            let rebuildSummary = try await index.rebuild(libraries: libraries)
            #expect(rebuildSummary.totalIndexedDocuments == 6)
            #expect(rebuildSummary.unavailableLibraryIDs.isEmpty)

            // Disconnect libB by removing its folder on disk.
            try FileManager.default.removeItem(at: libBRoot)

            // All connected libraries -> only libA and libC.
            let connectedHits = try await index.search("Shared Topic", in: libraries)
            #expect(Set(connectedHits.map(\.libraryID)) == [libA.id, libC.id])

            // Allowed [libA, libB] -> only libA (libB is disconnected, libC is not allowed).
            let allowedConnectedHits = try await index.search(
                "Shared Topic",
                in: libraries,
                allowedLibraryIDs: [libA.id, libB.id]
            )
            #expect(allowedConnectedHits.map(\.libraryID) == [libA.id])

            // Backlinks respect both connected status and allowed set.
            let libBBacklinks = try await index.backlinks(
                libraryID: libB.id,
                relativePath: "target.md",
                in: libraries,
                allowedLibraryIDs: [libA.id, libB.id]
            )
            #expect(libBBacklinks.isEmpty)

            let libCBacklinksDenied = try await index.backlinks(
                libraryID: libC.id,
                relativePath: "target.md",
                in: libraries,
                allowedLibraryIDs: [libA.id]
            )
            #expect(libCBacklinksDenied.isEmpty)

            let libABacklinks = try await index.backlinks(
                libraryID: libA.id,
                relativePath: "target.md",
                in: libraries,
                allowedLibraryIDs: [libA.id, libB.id]
            )
            #expect(libABacklinks.map(\.relativePath) == ["note.md"])

            // Rebuild while libB is disconnected succeeds and reports libB as unavailable.
            let partialRebuild = try await index.rebuild(libraries: libraries)
            #expect(partialRebuild.unavailableLibraryIDs == [libB.id])
            #expect(partialRebuild.totalIndexedDocuments == 4)
        }
    }

    // MARK: - Rebuild After Deleting Database

    @Test func rebuildAfterDeletingDatabaseRestoresSearchAndBacklinksWithoutTouchingLibraries() async throws {
        try await withTempWorkspace { workspace in
            let libARoot = workspace.appendingPathComponent("Notes", isDirectory: true)
            let libBRoot = workspace.appendingPathComponent("Reports", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)
            try FileManager.default.createDirectory(at: libARoot, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: libBRoot, withIntermediateDirectories: true)

            _ = try writeUTF8("# Architecture\n\nSee [Storage](storage.md) for SQLite FTS5 design.\n", to: "arch.md", in: libARoot)
            _ = try writeUTF8("# Storage Engine\n\nDisposable index.\n", to: "storage.md", in: libARoot)
            _ = try writeUTF8("<html><title>Latency Report</title><body><h1>FTS5 Timing</h1><p>Links to <a href=\"notes.md\">Notes</a></p></body></html>", to: "latency.html", in: libBRoot)
            _ = try writeUTF8("# Benchmark Notes\n\nMethod details.\n", to: "notes.md", in: libBRoot)

            let libA = LibraryRecord(displayName: "Notes", rootPath: libARoot.path)
            let libB = LibraryRecord(displayName: "Reports", rootPath: libBRoot.path)
            let libraries = [libA, libB]

            let invABefore = try snapshotDirectoryInventory(at: libARoot)
            let invBBefore = try snapshotDirectoryInventory(at: libBRoot)

            let original = try SearchIndex(databaseURL: dbURL)
            _ = try await original.rebuild(libraries: libraries)

            let expectedFTS5 = try await original.search("FTS5", in: libraries)
            let expectedBacklinksA = try await original.backlinks(libraryID: libA.id, relativePath: "storage.md", in: libraries)
            let expectedBacklinksB = try await original.backlinks(libraryID: libB.id, relativePath: "notes.md", in: libraries)

            #expect(expectedFTS5.count == 2)
            #expect(expectedBacklinksA.map(\.relativePath) == ["arch.md"])
            #expect(expectedBacklinksB.map(\.relativePath) == ["latency.html"])

            // Delete the SQLite database completely from disk.
            try SearchIndex.deleteDatabase(at: dbURL)
            #expect(!FileManager.default.fileExists(atPath: dbURL.path))

            // Open a fresh index at the deleted path and rebuild from the libraries.
            let rebuilt = try SearchIndex(databaseURL: dbURL)
            #expect(try await rebuilt.documentCount() == 0)
            let summary = try await rebuilt.rebuild(libraries: libraries)
            #expect(summary.totalIndexedDocuments == 4)
            #expect(try await rebuilt.integrityCheck() == true)

            #expect(try await rebuilt.search("FTS5", in: libraries) == expectedFTS5)
            #expect(try await rebuilt.backlinks(libraryID: libA.id, relativePath: "storage.md", in: libraries) == expectedBacklinksA)
            #expect(try await rebuilt.backlinks(libraryID: libB.id, relativePath: "notes.md", in: libraries) == expectedBacklinksB)

            // User library directories remain untouched.
            #expect(try snapshotDirectoryInventory(at: libARoot) == invABefore)
            #expect(try snapshotDirectoryInventory(at: libBRoot) == invBBefore)
        }
    }

    // MARK: - Oversized & Invalid UTF-8 Resilience

    @Test func syncHandlesOversizedAndInvalidUTF8FilesSafely() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("Mixed", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

            _ = try writeUTF8("# Normal Note\n\nSearchable normal phrase.\n", to: "normal.md", in: libRoot)
            _ = try writeUTF8("", to: "empty-note.md", in: libRoot)

            // Invalid UTF-8 file with .md extension should be skipped cleanly.
            let invalidURL = libRoot.appendingPathComponent("binary.md")
            try Data([0xFF, 0xFE, 0x80, 0xC0, 0xAF]).write(to: invalidURL, options: .atomic)

            // Oversized file relative to a small test limit (e.g. 512 bytes) still indexes its opening excerpt,
            // without reading content past the limit.
            let oversizedContent = "# Oversized Heading\n\nOpening searchable marker.\n"
                + String(repeating: "padding line\n", count: 100)
                + "\nTailMarkerBeyondLimit\n"
            _ = try writeUTF8(oversizedContent, to: "large.md", in: libRoot)

            let library = LibraryRecord(displayName: "Mixed", rootPath: libRoot.path)
            let index = try SearchIndex(databaseURL: dbURL)

            let summary = try await index.syncLibrary(library, maxFileBytes: 512)
            #expect(summary.indexedCount == 3)
            #expect(summary.skippedCount == 1)
            #expect(summary.totalIndexedInLibrary == 3)

            #expect(try await index.search("normal phrase", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["normal.md"])
            #expect(try await index.search("empty note", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["empty-note.md"])
            #expect(try await index.search("Oversized Heading", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["large.md"])
            #expect(try await index.search("Opening searchable marker", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["large.md"])
            #expect(try await index.search("TailMarkerBeyondLimit", allowedLibraryIDs: [library.id]).isEmpty)
        }
    }

    @Test func exclusionsAndCustomRevisionProviderWorkAcrossSyncOperations() async throws {
        #expect(SearchExclusions.isExcluded(relativePath: ".hidden/note.md", exclusions: []))
        #expect(SearchExclusions.isExcluded(relativePath: "docs/.secret.md", exclusions: []))
        #expect(SearchExclusions.isExcluded(relativePath: "docs/private/spec.md", exclusions: ["docs/private"]))
        #expect(SearchExclusions.isExcluded(relativePath: "docs/secret.md", exclusions: ["secret.md"]))
        #expect(!SearchExclusions.isExcluded(relativePath: "docs/public/spec.md", exclusions: ["docs/private", "secret.md"]))

        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("CustomRev", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

            _ = try writeUTF8("# Public Note\n\nVisible text.\n", to: "docs/public.md", in: libRoot)
            _ = try writeUTF8("# Private Note\n\nSubpath excluded text.\n", to: "docs/private/secret.md", in: libRoot)

            var library = LibraryRecord(displayName: "CustomRev", rootPath: libRoot.path)
            let index = try SearchIndex(databaseURL: dbURL)

            let customRev: @Sendable (DocumentItem, Data) -> String = { item, data in
                "custom:\(item.relativePath):\(data.count)"
            }

            let first = try await index.syncLibrary(library, revisionProvider: customRev)
            #expect(first.indexedCount == 2)
            let rev = try await index.indexedRevision(libraryID: library.id, relativePath: "docs/public.md")
            #expect(rev?.hasPrefix("custom:docs/public.md:") == true)

            // Adding a multi-segment subpath exclusion removes matching doc on single-document sync too.
            library.exclusions.append("docs/private")
            let syncedExcluded = try await index.syncDocument(
                relativePath: "docs/private/secret.md",
                in: library,
                revisionProvider: customRev
            )
            #expect(syncedExcluded == false)
            #expect(try await index.search("Subpath excluded text", allowedLibraryIDs: [library.id]).isEmpty)

            // Deleting a file on disk and calling syncDocument removes it from the index.
            try FileManager.default.removeItem(at: libRoot.appendingPathComponent("docs/public.md"))
            let syncedDeleted = try await index.syncDocument(relativePath: "docs/public.md", in: library)
            #expect(syncedDeleted == false)
            #expect(try await index.documentCount(for: library.id) == 0)
        }
    }
}
