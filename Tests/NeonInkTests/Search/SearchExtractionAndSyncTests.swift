import Foundation
@testable import NeonInkCore
import SQLite3
import Synchronization
import Testing

struct SearchExtractionAndSyncTests {
    @Test(arguments: [-1, Int.max])
    func `invalid byte limits leave every sync path unchanged`(_ limit: Int) async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            try writeUTF8("Original", to: "Plan.md", in: root)
            _ = try await index.syncLibrary(library)
            try writeUTF8("Changed", to: "Plan.md", in: root)
            await #expect(throws: (any Error).self) { try await index.syncDocument(relativePath: "Plan.md", in: library, maxFileBytes: limit) }
            await #expect(throws: (any Error).self) { try await index.syncLibrary(library, maxFileBytes: limit) }
            await #expect(throws: (any Error).self) { try await index.rebuild(libraries: [library], maxFileBytes: limit) }
            #expect(try await index.search("Original", in: [library]).count == 1)
        }
    }

    @Test func `excerpts trim only incomplete valid UTF8 scalars`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            try writeUTF8("A🌳", to: "Valid.md", in: root)
            try writeBytes(Data([0x41, 0xFF, 0x42, 0x43]), to: "Invalid.md", in: root)
            try writeBytes(Data([0x41, 0xED, 0xA0, 0x80]), to: "Surrogate.md", in: root)
            let summary = try await index.syncLibrary(library, maxFileBytes: 3)
            #expect(summary.skippedCount == 2)
            #expect(try await index.search("A", in: [library]).map(\.relativePath) == ["Valid.md"])
        }
    }

    @Test func `a replacement folder cannot expose or overwrite the registered library`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let moved = workspace.appendingPathComponent("Moved")
            try writeUTF8("Original #travel", to: "Plan.md", in: root)
            let identity = try #require(LibraryRootIdentity.capture(at: root))
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: identity)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            _ = try await index.syncLibrary(library)
            #expect(try await index.tagCounts(in: [library]) == ["travel": 1])
            try FileManager.default.moveItem(at: root, to: moved)
            #expect(try await index.search("Original", in: [library]).isEmpty)
            try writeUTF8("Replacement", to: "Plan.md", in: root)
            #expect(try await index.search("Original", in: [library]).isEmpty)
            #expect(try await index.searchWithSnippets("tag:travel", in: [library]).isEmpty)
            #expect(try await index.tagCounts(in: [library]).isEmpty)
            #expect(try await index.matchCount("Original", in: [library], allowedLibraryIDs: [library.id]) == 0)
            await #expect(throws: LibraryScanError.folderUnavailable(library.rootPath)) {
                try await index.syncDocument(relativePath: "Plan.md", in: library)
            }
            try FileManager.default.removeItem(at: root)
            try FileManager.default.moveItem(at: moved, to: root)
            #expect(try await index.search("Original", in: [library]).count == 1)
            #expect(try await index.search("Replacement", in: [library]).isEmpty)
        }
    }

    @Test func `direct sync respects Finder visibility and package boundaries`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            let paths = ["Plan.md", "Hidden/Plan.md", "Archive.app/Plan.md", "Visible/Plan.md"]
            for path in paths { try writeUTF8("Original", to: path, in: root) }
            for path in ["Plan.md", "Hidden"] {
                var url = root.appendingPathComponent(path)
                var values = URLResourceValues()
                values.isHidden = true
                try url.setResourceValues(values)
            }
            let discovered = try LibraryFileSystem.scanLibrary(library).get()
            #expect(discovered.map(\.relativePath) == ["Visible/Plan.md"])
            for path in paths { try await index.syncDocument(relativePath: path, in: library) }
            #expect(try await index.search("Original", in: [library]).map(\.relativePath) == ["Visible/Plan.md"])
        }
    }

    @Test func `backlink offset identifies the linked repetition`() throws {
        let result = MarkdownRecordExtractor.extract(source: "The plan, see [plan](Plan.md).", fallbackTitle: "Test") { _ in }
        let reference = try #require(result.references["Plan.md"]?.first)
        #expect(reference.label == "plan")
        #expect(reference.labelOffset == 14)
    }

    @Test func `html heading backlinks use their own text and preserve link order`() async throws {
        try await withTempWorkspace { workspace in
            let (root, library, index) = try notesIndex(in: workspace)
            try writeUTF8("# Lagoon", to: "Lagoon.md", in: root)
            try writeUTF8("""
            <h1>🌌 <a href="Lagoon.md">Night</a> &amp; day</h1>
            <p>Earlier <a href="Lagoon.md">forecast</a>.</p>
            <h2>See <a href="Lagoon.md"><b>blue</b> hour</a>
                and <a href="Lagoon.md">dawn</a></h2>
            <p>Later <a href="Lagoon.md">forecast</a>.</p>
            <h3>\(String(repeating: "雪", count: 90)) <a href="Lagoon.md">tripod</a> before sunrise
            """, to: "Forecast.html", in: root)
            _ = try await index.syncLibrary(library)
            let sources = try await index.backlinks(libraryID: library.id, relativePath: "Lagoon.md", in: [library])
            let rows = SearchPresentationAdapter.makeBacklinkRowItems(
                from: sources, libraryNamesByID: [:], targetLibraryID: library.id
            )
            try #require(rows.count == 6)
            #expect(rows.prefix(5).map(\.sourceHeading) == [
                "🌌 Night & day", "🌌 Night & day", "See blue hour and dawn", "See blue hour and dawn", "See blue hour and dawn"
            ])
            #expect(rows.prefix(5).map(\.contextSnippet) == [
                "🌌 Night & day", "Earlier forecast.", "See blue hour and dawn", "See blue hour and dawn", "Later forecast."
            ])
            #expect(rows.last?.sourceHeading?.hasSuffix("tripod before sunrise") == true)
            #expect(rows.last?.contextSnippet?.hasSuffix("tripod before sunrise") == true)
            #expect(rows.allSatisfy { $0.sourceHeadingSlug == nil })
            #expect(Set(rows.map(\.id)).count == 6)
            #expect(rows.map { $0.occurrence?.index } == Array(0..<6))

            // Two links in one heading share an excerpt. Their fragments show which came first.
            try writeUTF8("<h2><a href=\"Lagoon.md#dawn\">Dawn</a> and <a href=\"Lagoon.md#blue\">blue hour</a></h2>",
                          to: "Order.html", in: root)
            _ = try await index.syncLibrary(library)
            let ordered = try await index.backlinks(libraryID: library.id, relativePath: "Lagoon.md", in: [library])
                .filter { $0.relativePath == "Order.html" }
            let orderedRows = SearchPresentationAdapter.makeBacklinkRowItems(
                from: ordered, libraryNamesByID: [:], targetLibraryID: library.id
            )
            #expect(orderedRows.map { $0.occurrence?.href } == ["Lagoon.md#dawn", "Lagoon.md#blue"])
        }
    }

    @Test func `only resolved references follow A changing implicit link`() async throws {
        try await withTempWorkspace { workspace in
            let (root, library, index) = try notesIndex(in: workspace)
            try writeUTF8("# First", to: "Plan.md", in: root)
            try writeUTF8("# Second", to: "Plan.markdown", in: root)
            try writeUTF8("[Implicit](Plan)\n\n[Explicit](Plan.markdown)", to: "Notes.md", in: root)
            _ = try await index.syncLibrary(library)
            func excerpts(_ path: String) async throws -> [String] {
                let sources = try await index.backlinks(libraryID: library.id, relativePath: path, in: [library])
                return SearchPresentationAdapter.makeBacklinkRowItems(
                    from: sources, libraryNamesByID: [:], targetLibraryID: library.id
                ).compactMap(\.contextSnippet)
            }
            #expect(try await excerpts("Plan.md") == ["Implicit"])
            #expect(try await excerpts("Plan.markdown") == ["Explicit"])
            try FileManager.default.removeItem(at: root.appendingPathComponent("Plan.md"))
            _ = try await index.syncDocument(relativePath: "Plan.md", in: library)
            #expect(try await excerpts("Plan.markdown") == ["Implicit", "Explicit"])
        }
    }

    @Test func `backlink excerpts follow real links and survive a cache rebuild`() async throws {
        try await withTempWorkspace { workspace in
            let folder = workspace.appendingPathComponent("Field Notes")
            let library = LibraryRecord(displayName: "Field Notes", rootPath: folder.path)
            let database = workspace.appendingPathComponent("search.sqlite")
            try writeUTF8("# Lagoon", to: "Lagoon.md", in: folder)
            try writeUTF8("""
            # Aurora
            ## Exposure
            🌌 Set the **exposure** near [the lagoon](Lagoon.md) after midnight.
            ## Exposure
            \(String(repeating: "🌲", count: 120)) Pack the [tripod](Lagoon.md) before leaving.
            """, to: "Aurora.md", in: folder)
            try writeUTF8("""
            <h2>Timing</h2><script>let privateString = '<a href="Lagoon.md">hidden</a>';</script>
            <p>Check <a href="Lagoon.md#start">blue hour</a> &amp; the tide.</p>
            """, to: "Forecast.html", in: folder)
            func references(_ index: SearchIndex) async throws -> [BacklinkRowItem] {
                let sources = try await index.backlinks(libraryID: library.id, relativePath: "Lagoon.md", in: [library])
                #expect(sources.map(\.relativePath) == ["Aurora.md", "Forecast.html"])
                return SearchPresentationAdapter.makeBacklinkRowItems(
                    from: sources, libraryNamesByID: [library.id: library.displayName], targetLibraryID: library.id
                )
            }
            let index = try SearchIndex(databaseURL: database)
            _ = try await index.syncLibrary(library)
            let rows = try await references(index)
            #expect(Set(rows.map(\.id)).count == 3)
            #expect(rows.map(\.linkText) == ["the lagoon", "tripod", nil])
            #expect(rows.map(\.sourceHeadingSlug) == ["exposure", "exposure-1", nil])
            let snippets = rows.compactMap(\.contextSnippet)
            try #require(snippets.count == 3)
            #expect(snippets[0].contains("exposure near the lagoon after midnight"))
            #expect(snippets[1].contains("Pack the tripod"))
            #expect(snippets[1].unicodeScalars.count <= 86)
            #expect(snippets[2] == "Check blue hour & the tide.")
            // These words sit outside the link, so only the excerpt can match them.
            #expect(BacklinksPresentation.filter(rows, query: "Pack the").map(\.id) == [rows[1].id])
            let labeled = BacklinkRowItem(
                sourceDocumentID: DocumentID(libraryID: library.id, relativePath: "Aurora.md"), sourceTitle: "Aurora",
                libraryName: "Field Notes", linkText: "tripod", contextSnippet: "Bring it before leaving"
            )
            #expect(BacklinksPresentation.filter([labeled], query: "tripod") == [labeled])
            try SearchDatabase(url: database).run("PRAGMA user_version = 3")
            let reopened = try SearchIndex(databaseURL: database)
            #expect(reopened.didRecoverFromCorruption)
            _ = try await reopened.rebuild(libraries: [library])
            #expect(try await references(reopened) == rows)
            let stable = try await reopened.syncLibrary(library)
            #expect(stable.unchangedCount == 3)
        }
    }

    @Test func `heading destinations use the full marked title and every prior slug`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let title = "One two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen Lagoon"
            try writeUTF8("## FooBar\n## Foo.Bar\n## \(title)\n\nUnrelated prose", to: "Plan.md", in: root)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            _ = try await index.syncLibrary(library)
            let long = try await index.searchWithSnippets("lag", in: [library])
            let hit = try #require(long.first)
            #expect(hit.matchedHeading == title)
            #expect(hit.matchedHeadingSlug == OutlineHeading.makeSlug(from: title))
            let range = (hit.snippet as NSString).range(of: "Lagoon")
            #expect(hit.highlights == [.init(location: range.location, length: range.length)])
            let second = try await index.searchWithSnippets("bar", in: [library])
            #expect(second.first?.matchedHeading == "Foo.Bar")
            #expect(second.first?.matchedHeadingSlug == "foobar-1")
        }
    }

    @Test func `phrase matches cannot cross heading boundaries`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            try writeUTF8("## Alpha\n\nUnrelated text\n\n## Beta", to: "Apart.md", in: root)
            try writeUTF8("## Intro\n\n## Alpha Beta", to: "Together.md", in: root)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            _ = try await index.syncLibrary(library)
            let query = "alpha be"
            #expect(try await index.search(query, in: [library]).map(\.relativePath) == ["Together.md"])
            #expect(try await index.matchCount(query, in: [library], allowedLibraryIDs: [library.id]) == 1)
            let hits = try await index.searchWithSnippets(query, in: [library])
            #expect(hits.map(\.matchedHeading) == ["Alpha Beta"])
            #expect(hits.first?.snippet == "Intro Alpha Beta")
            #expect(hits.first?.highlights == [.init(location: 6, length: 10)])
            #expect(try await index.search("\u{E000}", in: [library]).isEmpty)
        }
    }

    @Test func `empty headings reserve outline slugs in search results`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            try writeUTF8("# Untitled Heading\n#\n# Untitled Heading 1", to: "Plan.md", in: root)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            _ = try await index.syncLibrary(library)
            let hits = try await index.searchWithSnippets("1", allowedLibraryIDs: [library.id])
            #expect(hits.first?.matchedHeadingSlug == "untitled-heading-1-1")
        }
    }

    @Test func `numbered heading search and upgraded backlinks agree after reopening`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let database = workspace.appendingPathComponent("search.sqlite")
            try writeUTF8("# Lagoon", to: "Lagoon.md", in: root)
            try writeUTF8("# Foo\n# Foo\n# Foo-1\n[Water](Lagoon.md)", to: "Plan.md", in: root)
            try writeUTF8("# Foo\n# Foo-1\n# Foo\n[Water](Lagoon.md)", to: "Route.md", in: root)
            let original = try SearchIndex(databaseURL: database)
            _ = try await original.syncLibrary(library)
            try SearchDatabase(url: database).run("PRAGMA user_version = 4")
            let upgraded = try SearchIndex(databaseURL: database)
            #expect(upgraded.didRecoverFromCorruption)
            let refreshed = try await upgraded.rebuild(libraries: [library])
            #expect(refreshed.totalIndexedDocuments == 3)
            let reopened = try SearchIndex(databaseURL: database)
            let stable = try await reopened.syncLibrary(library)
            #expect(stable.unchangedCount == 3)
            let hits = try await reopened.searchWithSnippets("1", allowedLibraryIDs: [library.id])
            #expect(hits.first { $0.result.relativePath == "Plan.md" }?.matchedHeadingSlug == "foo-1-1")
            #expect(hits.first { $0.result.relativePath == "Route.md" }?.matchedHeadingSlug == "foo-1")
            let sources = try await reopened.backlinks(libraryID: library.id, relativePath: "Lagoon.md", in: [library])
            let rows = SearchPresentationAdapter.makeBacklinkRowItems(
                from: sources, libraryNamesByID: [:], targetLibraryID: library.id
            )
            #expect(rows.map(\.sourceHeadingSlug) == ["foo-1-1", "foo-2"])
        }
    }

    // MARK: - Synthetic Fixture Helpers

    private func withTempWorkspace(_ test: (URL) async throws -> Void) async throws {
        let workspace = try makeTempDirectory(prefix: "NeonInkSearch")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try await test(workspace)
    }

    /// Opens an empty index for a Notes library before the test writes any files.
    private func notesIndex(in workspace: URL) throws -> (root: URL, library: LibraryRecord, index: SearchIndex) {
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        return try (root, library, SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite")))
    }

    /// Contents alone miss a file rewritten with the same bytes. Its inode, its modification
    /// date or its folder's date changes. This compares two moments and can't see every write in between.
    private struct LibraryFootprint: Equatable {
        struct Stamp: Equatable {
            let inode: UInt64
            let seconds: Int
            let nanoseconds: Int
        }

        let contents: [String: DirectoryEntrySnapshot]
        let stamps: [String: Stamp]
    }

    private func footprint(of root: URL) throws -> LibraryFootprint {
        var stamps: [String: LibraryFootprint.Stamp] = [:]
        for path in try [""] + allEntries(in: root) {
            var info = stat()
            try #require(lstat(root.appendingPathComponent(path).path, &info) == 0)
            stamps[path] = .init(inode: UInt64(info.st_ino), seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
        }
        return try LibraryFootprint(contents: snapshotDirectoryInventory(at: root), stamps: stamps)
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

    // MARK: - Markdown Extraction & Link Resolution

    @Test func `extracts markdown title headings body and library links`() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
            let outsideRoot = workspace.appendingPathComponent("Outside", isDirectory: true)

            let outsideSecret = try writeUTF8("# Outside Secret\n", to: "secret.md", in: outsideRoot)
            _ = try writeUTF8("# Target Guide\n", to: "guide.md", in: libRoot)
            _ = try writeUTF8("# Implicit Note\n", to: "notes/implicit.md", in: libRoot)
            _ = try writeUTF8("# Spaced Doc\n", to: "notes/My Notes.md", in: libRoot)
            _ = try writeUTF8("<html><title>Bench</title><body><p>OK</p></body></html>", to: "reports/bench.html", in: libRoot)
            _ = try writeUTF8("# Excluded Draft\n", to: "drafts/hidden.md", in: libRoot)
            // Ignored links need their own existing targets. Otherwise a real link to the same note hides them.
            for name in ["image", "code"] { try writeUTF8("# Decoy\n", to: "decoys/\(name).md", in: libRoot) }

            let escapeSymlink = libRoot.appendingPathComponent("escape.md")
            try FileManager.default.createSymbolicLink(at: escapeSymlink, withDestinationURL: outsideSecret)

            let planSource = """
            # Migration Plan

            Read the [Main Guide](../guide.md#rollback) and [Benchmark Report](/reports/bench.html).
            Also check [Implicit](./implicit), [Spaced](My%20Notes.md), and [Ref Link][ref-guide].
            Ignore [Self](plan.md#top), [Anchor](#steps), [Web](https://example.com), [Missing](missing.md),
            [Traversal](../../Outside/secret.md), [Symlink](../escape.md), [Excluded](../drafts/hidden.md),
            and ![Diagram](../decoys/image.md).

            ## Rollback [Steps](../reports/bench.html)

            | Stage | Owner |
            | --- | --- |
            | Canary | Platform |

            ```markdown
            [Fake Link In Code](../decoys/code.md)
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
            #expect(record.references["../guide.md"]?.map(\.label) == ["Ref Link"])
            #expect(record.references["../reports/bench.html"]?.map(\.label) == ["Steps"])
            #expect(record.references["../reports/bench.html"]?.map(\.heading) == ["Rollback Steps"])

            // Fallback to filename stem when no H1 heading exists.
            let noH1Source = "## Subsection Only\n\nPlain body paragraph."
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

    @Test func `extracts script free HTML text headings entities and links`() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("Reports", isDirectory: true)
            let outsideRoot = workspace.appendingPathComponent("Outside", isDirectory: true)

            _ = try writeUTF8("# Outside\n", to: "outside.md", in: outsideRoot)
            _ = try writeUTF8("# Migration Plan\n", to: "plans/migration.md", in: libRoot)
            _ = try writeUTF8("<html><body><p>Summary</p></body></html>", to: "reports/summary.html", in: libRoot)
            _ = try writeUTF8("# Excluded\n", to: "archive/old.md", in: libRoot)
            for name in ["style", "script", "comment", "data", "template"] {
                try writeUTF8("# Decoy\n", to: "decoys/\(name).md", in: libRoot)
            }

            let htmlSource = """
            <!DOCTYPE html>
            <html lang="en">
            <head>
              <meta charset="utf-8">
              <title>Q2 Latency &amp; Memory Report</title>
              <link rel="stylesheet" href="../decoys/style.md">
              <style>
                .css-secret-token { color: red; }
              </style>
              <script>
                const scriptSecretToken = "never-index-js";
                const fakeAnchor = '<a href="../decoys/script.md">fake</a>';
                if (1 < 2 && 3 > 2) { console.log("ok"); }
              </script>
              <script src="app.js" />
            </head>
            <body>
              <!-- commentSecretToken <a href="../decoys/comment.md">commented</a> -->
              <svg><title>Icon Title Must Not Win</title></svg>
              <h1>Latency &amp; Throughput</h1>
              <p>Read <a title="a > b" data-href="../decoys/data.md" href="../plans/migration.md#rollback">Migration Plan</a>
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
                <a href="../decoys/template.md">template-link</a>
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
            let h1OnlyHTML = "<html><body><svg><title>Icon Title</title></svg><h1>Headline Fallback</h1><p>Body text</p></body></html>"
            let h1Record = SearchRecord.make(
                item: makeItem(relativePath: "reports/h1only.html", in: library),
                library: library,
                revision: "1",
                source: h1OnlyHTML
            )
            #expect(h1Record.title == "Headline Fallback")

            let untitledHTML = "<html><body><p>Just prose</p></body></html>"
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

    @Test func `incremental sync handles updates replacements exclusions deletions and zero writes`() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("WorkspaceLib", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("app-support/search.sqlite", isDirectory: false)

            _ = try writeUTF8("# Alpha Plan\n\nSee [Target](./target.md) for details.\n", to: "alpha.md", in: libRoot)
            _ = try writeUTF8("# Target Spec\n\nOriginal target body.\n", to: "target.md", in: libRoot)
            _ = try writeUTF8("# Secondary Spec\n\nSecond target body.\n", to: "secondary.md", in: libRoot)
            _ = try writeUTF8("<html><title>Report</title><body><p>Benchmark telemetry <a href=\"target.md\">Target</a></p></body></html>", to: "report.html", in: libRoot)
            _ = try writeUTF8("# Draft Note\n\nSecret draft phrase.\n", to: "drafts/scratch.md", in: libRoot)
            _ = try writeUTF8("# Node Module\n\nIgnored vendor phrase.\n", to: "node_modules/pkg/readme.md", in: libRoot)

            var library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
            let beforeSync = try footprint(of: libRoot)

            let index = try SearchIndex(databaseURL: dbURL)
            let firstSync = try await index.syncLibrary(library)
            #expect(firstSync.indexedCount == 5)
            #expect(firstSync.unchangedCount == 0)
            #expect(firstSync.deletedCount == 0)
            #expect(firstSync.totalIndexedInLibrary == 5)

            // Verify zero writes inside user library folder.
            #expect(try footprint(of: libRoot) == beforeSync)

            // Default exclusions skipped node_modules.
            #expect(try await index.search("vendor phrase", allowedLibraryIDs: [library.id]).isEmpty)
            let targetBacklinks = try await index.backlinks(
                libraryID: library.id,
                relativePath: "target.md",
                allowedLibraryIDs: [library.id]
            )
            #expect(targetBacklinks.map(\.relativePath) == ["alpha.md", "report.html"])

            let noopSync = try await index.syncLibrary(library)
            #expect(noopSync.indexedCount == 0)
            #expect(noopSync.unchangedCount == 5)
            #expect(noopSync.deletedCount == 0)
            #expect(try footprint(of: libRoot) == beforeSync)

            _ = try writeUTF8("# Alpha Revised\n\nUpdated narrative pointing to [Secondary](./secondary.md).\n", to: "alpha.md", in: libRoot)
            let afterEdit = try footprint(of: libRoot)
            let singleUpdated = try await index.syncDocument(relativePath: "alpha.md", in: library)
            #expect(singleUpdated == true)
            let singleNoop = try await index.syncDocument(relativePath: "alpha.md", in: library)
            #expect(singleNoop == false)
            #expect(try footprint(of: libRoot) == afterEdit)

            #expect(try await index.search("Alpha Plan", allowedLibraryIDs: [library.id]).isEmpty)
            #expect(try await index.search("Updated narrative", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["alpha.md"])
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "target.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["report.html"])
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "secondary.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["alpha.md"])

            library.exclusions.append("drafts")
            try FileManager.default.removeItem(at: libRoot.appendingPathComponent("report.html"))

            let afterDelete = try footprint(of: libRoot)
            let afterDeleteAndExclude = try await index.syncLibrary(library)
            #expect(try footprint(of: libRoot) == afterDelete)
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

    @Test func `scopes search and backlinks by allowed and connected libraries`() async throws {
        try await withTempWorkspace { workspace in
            let libARoot = workspace.appendingPathComponent("LibA", isDirectory: true)
            let libBRoot = workspace.appendingPathComponent("LibB", isDirectory: true)
            let libCRoot = workspace.appendingPathComponent("LibC", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("db/search.sqlite", isDirectory: false)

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
            // Every library has a backlink to deny before one disconnects and another loses access.
            for library in libraries {
                let links = try await index.backlinks(libraryID: library.id, relativePath: "target.md", in: libraries)
                #expect(links.map(\.documentID) == [DocumentID(libraryID: library.id, relativePath: "note.md")])
            }

            try FileManager.default.removeItem(at: libBRoot)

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

    @Test func `rebuild after deleting database restores search and backlinks without touching libraries`() async throws {
        try await withTempWorkspace { workspace in
            let libARoot = workspace.appendingPathComponent("Notes", isDirectory: true)
            let libBRoot = workspace.appendingPathComponent("Reports", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)

            _ = try writeUTF8("# Architecture\n\nSee [Storage](storage.md) for SQLite FTS5 design.\n", to: "arch.md", in: libARoot)
            _ = try writeUTF8("# Storage Engine\n\nDisposable index.\n", to: "storage.md", in: libARoot)
            _ = try writeUTF8("<html><title>Latency Report</title><body><h1>FTS5 Timing</h1><p>Links to <a href=\"notes.md\">Notes</a></p></body></html>", to: "latency.html", in: libBRoot)
            _ = try writeUTF8("# Benchmark Notes\n\nMethod details.\n", to: "notes.md", in: libBRoot)

            let libA = LibraryRecord(displayName: "Notes", rootPath: libARoot.path)
            let libB = LibraryRecord(displayName: "Reports", rootPath: libBRoot.path)
            let libraries = [libA, libB]

            let beforeA = try footprint(of: libARoot)
            let beforeB = try footprint(of: libBRoot)

            let original = try SearchIndex(databaseURL: dbURL)
            _ = try await original.rebuild(libraries: libraries)

            let expectedFTS5 = try await original.search("FTS5", in: libraries)
            let expectedBacklinksA = try await original.backlinks(libraryID: libA.id, relativePath: "storage.md", in: libraries)
            let expectedBacklinksB = try await original.backlinks(libraryID: libB.id, relativePath: "notes.md", in: libraries)

            #expect(expectedFTS5.count == 2)
            #expect(expectedBacklinksA.map(\.relativePath) == ["arch.md"])
            #expect(expectedBacklinksB.map(\.relativePath) == ["latency.html"])

            try SearchIndex.deleteDatabase(at: dbURL)
            #expect(!FileManager.default.fileExists(atPath: dbURL.path))

            let rebuilt = try SearchIndex(databaseURL: dbURL)
            #expect(try await rebuilt.documentCount() == 0)
            let summary = try await rebuilt.rebuild(libraries: libraries)
            #expect(summary.totalIndexedDocuments == 4)
            #expect(try await rebuilt.integrityCheck() == true)

            #expect(try await rebuilt.search("FTS5", in: libraries) == expectedFTS5)
            #expect(try await rebuilt.backlinks(libraryID: libA.id, relativePath: "storage.md", in: libraries) == expectedBacklinksA)
            #expect(try await rebuilt.backlinks(libraryID: libB.id, relativePath: "notes.md", in: libraries) == expectedBacklinksB)

            #expect(try footprint(of: libARoot) == beforeA)
            #expect(try footprint(of: libBRoot) == beforeB)
        }
    }

    @Test func `combining mark backlinks`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["Private"])
            let source = "Trips/\u{301}Route.md"
            let marked = "\u{301}Map.md"
            let paths = ["Other.md", "Trips/Other.md", marked, "Trips/\(marked)", "Private/\(marked)"]
            for path in paths { try writeUTF8("# Map", to: path, in: root) }
            try writeUTF8("[near](Other.md) [root](/\(marked)) [private](../Private/\(marked))", to: source, in: root)
            try writeUTF8("[[Trips/\u{301}Route]]", to: "Guide.md", in: root)
            try writeUTF8("[[\u{301}Route]]", to: "Short.md", in: root)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            _ = try await index.syncLibrary(library)
            func backlinks(_ path: String) async throws -> [String] {
                try await index.backlinks(libraryID: library.id, relativePath: path, in: [library]).map(\.relativePath)
            }
            #expect(try await backlinks("Trips/Other.md") == [source])
            #expect(try await backlinks("Other.md").isEmpty)
            #expect(try await backlinks(marked) == [source])
            #expect(try await backlinks("Trips/\(marked)").isEmpty)
            #expect(try await backlinks(source).sorted() == ["Guide.md", "Short.md"])
            let id = DocumentID(libraryID: library.id, relativePath: source)
            #expect(SearchLinkResolver.candidateTargets(forHref: "/\(marked)", from: id, in: library) == [marked])
            #expect(SearchLinkResolver.resolveLocalLink(href: "./\(marked)", from: id, in: library) == "Trips/\(marked)")
            #expect(SearchLinkResolver.resolveLocalLink(href: "../\(marked)", from: id, in: library) == marked)
            #expect(LibraryFileSystem.isPathExcluded(relativePath: "A/Private/\(marked)", exclusions: ["A/Private"]))
            #expect(LibraryFileSystem.isPathExcluded(relativePath: "Trips/\(marked)", exclusions: ["Trips/\(marked)"]))
            #expect(SearchExclusions.isExcluded(relativePath: "Private/\(marked)", in: library))
            #expect(LibraryFileSystem.isPathExcluded(relativePath: "Trips/\(marked)", exclusions: ["Trips/**"]))
            #expect(LibraryFileSystem.isPathExcluded(relativePath: ".\(marked)", exclusions: []))
            #expect(LibraryFileSystem.isPathExcluded(relativePath: marked, exclusions: ["./\(marked)"]))
        }
    }

    @Test func `inventory resolution agrees with live links and preserves ambiguous and escaped fallbacks`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            var library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            library.exclusions = ["Private"]
            let sourcePath = "Projects/Plan.md"
            let source = """
            # Site  visit
            [Nearby](List.md) [Other](../Reports/Photo-1.md) [Again](List.md)
            [Unicode](../Caf%C3%A9.md) [Space](../Trip%20notes.md) [Implicit](../A)
            [Anchor](List.md#map) [Outside](../../Elsewhere.md) [Private](../Private/Draft.md)
            [Missing](Lost.md) [Self](Plan.md) [Remote](https://example.org/)
            """
            try writeUTF8(source, to: sourcePath, in: root)
            for path in ["Projects/List.md", "Reports/Photo-1.md", "Café.md", "Trip notes.md", "A.md", "A.markdown", "Private/Draft.md"] {
                try writeUTF8("title", to: path, in: root)
            }
            let item = makeItem(relativePath: sourcePath, in: library)
            let paths = Set(try LibraryFileSystem.scanLibrary(library).get().map(\.relativePath))
            func target(_ href: String) -> String? {
                SearchLinkResolver.scannedTarget(href, from: item.id, in: paths)
            }
            #expect(target("List.md") == "Projects/List.md")
            #expect(target("../Reports/Photo-1.md") == "Reports/Photo-1.md")
            for href in ["../A", "../Caf%C3%A9.md", "../Trip%20notes.md", "List.md#map", "List.md?v=2",
                         "../../A.md", "sub/../List.md", "../Private/Draft.md", "Lost.md", "Plan.md", "/A.md"] {
                #expect(target(href) == nil)
            }
            let normal = SearchRecord.make(item: item, library: library, revision: "rev", source: source)
            let fast = SearchRecord.make(item: item, library: library, revision: "rev", source: source, discoveredPaths: paths)
            #expect(fast == normal)
        }
    }

    @Test func `whitespace shortcuts preserve blocks inline spacing and Unicode`() {
        for clean in ["", "A", "12. Costs (EUR)", "One two three", "0 / 1 + 2 = 2"] {
            #expect(WhitespaceNormalizer.block(clean) == clean)
            #expect(WhitespaceNormalizer.inline(clean) == clean)
        }
        let raw = "  A  B\tC\n\n  D\u{00a0}東京\u{3000}👩‍💻   "
        #expect(WhitespaceNormalizer.block(raw) == "A B C\nD 東京 👩‍💻")
        #expect(WhitespaceNormalizer.inline(raw) == "A B C D 東京 👩‍💻")
        #expect(WhitespaceNormalizer.inline("one \t  two ") == "one two")
    }

    @Test func `index progress stays quiet on fast syncs and throttles counts until the transaction ends`() {
        let events = Mutex<[SearchIndexProgress?]>([])
        let receive: SearchIndexProgress.Handler = { event in events.withLock { $0.append(event) } }
        let first = UUID()
        let second = UUID()
        let start = ContinuousClock.now
        var fast = SearchIndexProgressReporter(receive, start: start)
        fast.update(libraryID: first, completed: 0, total: 2, now: start)
        fast.update(libraryID: first, completed: 1, total: 2, now: start + .milliseconds(499))
        fast.finish()
        #expect(events.withLock { $0.isEmpty })

        var rebuild = SearchIndexProgressReporter(receive, start: start)
        rebuild.update(libraryID: first, completed: 1, total: 4, now: start + .milliseconds(500))
        rebuild.update(libraryID: first, completed: 2, total: 4, now: start + .milliseconds(550))
        rebuild.update(libraryID: first, completed: 3, total: 4, now: start + .milliseconds(600))
        rebuild.update(libraryID: second, completed: 0, total: 8, now: start + .milliseconds(610))
        rebuild.finish()
        let published = events.withLock { $0 }
        #expect(published == [
            SearchIndexProgress(libraryID: first, completed: 1, total: 4),
            SearchIndexProgress(libraryID: first, completed: 3, total: 4),
            SearchIndexProgress(libraryID: second, completed: 0, total: 8),
            nil
        ])
        #expect(published.first.flatMap { $0?.fraction } == 0.25)
    }

    @Test func `parallel preparation limits batches and writes in document order`() throws {
        let id = UUID()
        let items = (0..<300).map { i in
            let path = "Doc-\(i).md"
            return DocumentItem(
                id: DocumentID(libraryID: id, relativePath: path), title: path, fileName: path, relativePath: path,
                directoryPath: "", format: .markdown,
                fileSize: i == 151 ? SearchDocumentBatches.byteBudget + 1 : Int64(i + 1), modifiedAt: nil
            )
        }
        #expect(SearchDocumentBatches.endIndex(in: items, startingAt: 0) == SearchDocumentBatches.maximumCount)
        #expect(SearchDocumentBatches.endIndex(in: items, startingAt: 128) == 151)
        #expect(SearchDocumentBatches.endIndex(in: items, startingAt: 151) == 152)
        struct SizedInput: SearchBatchInput { let fileSize: Int64 }
        let nearBudget = SearchDocumentBatches.byteBudget - 1
        #expect(SearchDocumentBatches.endIndex(in: [nearBudget, 2].map(SizedInput.init), startingAt: 0) == 1)
        #expect(SearchDocumentBatches.endIndex(in: [nearBudget, 1, 1].map(SizedInput.init), startingAt: 0) == 2)

        let positions = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        let furthest = Mutex(-1)
        var writes: [String] = []
        try SearchDocumentBatches.process(items, serial: false, prepare: { item in
            furthest.withLock { $0 = max($0, positions[item.id] ?? .max) }
            return item.relativePath
        }) { item, prepared in
            #expect(item.relativePath == prepared)
            // Nothing past the current batch may be in memory yet, on any number of workers.
            let batchEnd = [128, 151, 152, 280, 300].first { $0 > writes.count }
            #expect(furthest.withLock { $0 } < batchEnd ?? 0)
            writes.append(prepared)
        }
        #expect(writes == items.map(\.relativePath))
    }

    @Test func `freshly extracted links converge when the target vanishes after discovery`() async throws {
        try await withTempWorkspace { workspace in
            let (root, library, index) = try notesIndex(in: workspace)
            let target = try writeUTF8("Destination", to: "Target.md", in: root)
            for i in 0..<140 {
                try writeUTF8("Source \(i) [destination](Target.md)", to: "Source-\(i).md", in: root)
            }
            let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            try FileManager.default.removeItem(at: target)
            let summary = try await index.syncLibrary(library, snapshot: snapshot)
            #expect(summary.indexedCount == 140)
            #expect(summary.skippedCount == 1)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "Target.md", in: [library]).isEmpty)
            try writeUTF8("Destination", to: "Target.md", in: root)
            _ = try await index.syncDocument(relativePath: "Target.md", in: library)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "Target.md", in: [library]).count == 140)
        }
    }

    @Test func `snapshot sync checks SQLite independently and resolves links from unchanged sources`() async throws {
        try await withTempWorkspace { workspace in
            let (root, library, index) = try notesIndex(in: workspace)
            let scanner = LibrarySnapshotScanner()
            try writeUTF8("[Existing](First.md) and [Future](Later.md)", to: "Source.md", in: root)
            let first = try writeUTF8("First", to: "First.md", in: root)
            _ = try await index.syncLibrary(library)
            try FileManager.default.removeItem(at: first)
            try writeUTF8("Later", to: "Later.md", in: root)
            let snapshot = try await scanner.scanSnapshot(for: library).get()
            let reads = Mutex<[String]>([])
            await index.observeSyncForTesting { event in
                if case .read(let path) = event { reads.withLock { $0.append(path) } }
            }
            let summary = try await index.syncLibrary(library, snapshot: snapshot)
            #expect(summary.indexedCount == 1)
            #expect(summary.deletedCount == 1)
            let sourceID = DocumentID(libraryID: library.id, relativePath: "Source.md")
            let verified = snapshot.documents[sourceID]?.fileVersion?.hasWriteGeneration == true
            #expect(reads.withLock { $0.sorted() } == (verified ? ["Later.md"] : ["Later.md", "Source.md"]))
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "First.md", in: [library]).isEmpty)
            let links = try await index.backlinks(libraryID: library.id, relativePath: "Later.md", in: [library])
            #expect(links.map(\.relativePath) == ["Source.md"])

            // Simulate an empty database alongside a complete, current library baseline.
            try await index.reset()
            let repaired = try await index.syncLibrary(library, snapshot: snapshot)
            #expect(repaired.indexedCount == 2)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "Later.md", in: [library]) == links)
        }
    }

    @Test func `matching index rows still detect edits and deletions after the scan`() async throws {
        try await withTempWorkspace { workspace in
            let (root, library, index) = try notesIndex(in: workspace)
            try writeUTF8("[Before](A.md)", to: "Plan.md", in: root)
            try writeUTF8("Alpha", to: "A.md", in: root)
            try writeUTF8("Beta", to: "B.md", in: root)
            let deleted = try writeUTF8("Vanished", to: "Gone.md", in: root)
            let scanner = LibrarySnapshotScanner()
            let snapshot = try await scanner.scanSnapshot(for: library).get()
            _ = try await index.syncLibrary(library, snapshot: snapshot)

            try writeUTF8("[Edited](B.md)", to: "Plan.md", in: root)
            try FileManager.default.removeItem(at: deleted)
            let result = try await index.syncLibrary(library, snapshot: snapshot)
            #expect(result.indexedCount == 1)
            #expect(result.deletedCount == 1)
            #expect(try await index.search("Edited", in: [library]).map(\.relativePath) == ["Plan.md"])
            #expect(try await index.search("Vanished", in: [library]).isEmpty)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "A.md", in: [library]).isEmpty)
            let links = try await index.backlinks(libraryID: library.id, relativePath: "B.md", in: [library])
            #expect(links.map(\.relativePath) == ["Plan.md"])
        }
    }

    @Test func `matching rows without write counters are read again`() async throws {
        try await withTempWorkspace { workspace in
            let (root, library, index) = try notesIndex(in: workspace)
            try writeUTF8("Original", to: "Plan.md", in: root)
            _ = try await index.syncLibrary(library)
            let scanner = LibrarySnapshotScanner(readWriteGeneration: { _ in nil })
            let snapshot = try await scanner.scanSnapshot(for: library).get()
            let activity = Mutex<[SearchIndex.SyncActivity]>([])
            await index.observeSyncForTesting { event in activity.withLock { $0.append(event) } }
            let result = try await index.syncLibrary(library, snapshot: snapshot)
            #expect(result.unchangedCount == 1)
            #expect(activity.withLock { $0 } == [.read("Plan.md"), .hash("Plan.md")])
        }
    }

    @Test func `snapshot digest cannot label different bytes and exclusions supersede an old scan`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            var library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            try writeUTF8("before", to: "Plan.md", in: root)
            let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            try writeUTF8("edited", to: "Plan.md", in: root)
            let activity = Mutex<[SearchIndex.SyncActivity]>([])
            await index.observeSyncForTesting { event in activity.withLock { $0.append(event) } }
            _ = try await index.syncLibrary(library, snapshot: snapshot)
            #expect(activity.withLock { $0 } == [.read("Plan.md"), .hash("Plan.md")])
            let current = try await index.search("edited", in: [library])
            #expect(current.map(\.revision) == [DocumentRevisionHasher.sha256Hex(data: Data("edited".utf8))])
            library.exclusions.append("Plan.md")
            try writeUTF8("included", to: "New.md", in: root)
            _ = try await index.syncLibrary(library, snapshot: snapshot)
            let remaining = try await index.indexedRevisions(for: library.id)
            #expect(Set(remaining.keys) == ["New.md"])
        }
    }

    @Test func `snapshot sync rolls back if the library is replaced during indexing`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Notes")
            let moved = workspace.appendingPathComponent("Old Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            try writeUTF8("original", to: "Plan.md", in: root)
            _ = try await index.syncLibrary(library)
            let original = try await index.indexedRevisions(for: library.id)
            try writeUTF8("new revision", to: "Plan.md", in: root)
            let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            await index.observeSyncForTesting { event in
                guard case .read = event else { return }
                do {
                    try FileManager.default.moveItem(at: root, to: moved)
                    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                } catch {
                    Issue.record(error)
                }
            }
            await #expect(throws: LibraryScanError.folderUnavailable(library.rootPath)) {
                try await index.syncLibrary(library, snapshot: snapshot)
            }
            #expect(try await index.indexedRevisions(for: library.id) == original)
        }
    }

    @Test func `snapshot sync preserves the index when the scanned library folder was replaced`() async throws {
        try await withTempWorkspace { workspace in
            let (root, library, index) = try notesIndex(in: workspace)
            try writeUTF8("original", to: "Plan.md", in: root)
            let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            _ = try await index.syncLibrary(library, snapshot: snapshot)
            try FileManager.default.moveItem(at: root, to: workspace.appendingPathComponent("Moved"))
            try writeUTF8("replacement", to: "Other.md", in: root)
            await #expect(throws: LibraryScanError.folderUnavailable(library.rootPath)) {
                try await index.syncLibrary(library, snapshot: snapshot)
            }
            let remaining = try await index.indexedRevisions(for: library.id)
            #expect(Set(remaining.keys) == ["Plan.md"])
        }
    }

    // MARK: - Oversized & Invalid UTF-8 Resilience

    @Test func `launch remembers the source of an oversized excerpt without changing its search revision`() async throws {
        try await withTempWorkspace { workspace in
            let root = workspace.appendingPathComponent("Reports")
            let database = workspace.appendingPathComponent("search.sqlite")
            let library = LibraryRecord(displayName: "Reports", rootPath: root.path)
            let scanner = LibrarySnapshotScanner()
            let padding = String(repeating: " ", count: DocumentLoader.defaultMaxRenderBytes)
            try writeUTF8("Heading\n" + padding + "tailone", to: "Large.md", in: root)
            let first = try await scanner.scanSnapshot(for: library).get()
            let index = try SearchIndex(databaseURL: database)
            // A previous caller indexing the full file with a higher limit cannot
            // stand in for the bounded excerpt used at launch.
            let wholeRevision = try #require(first.documents.values.first?.revision)
            try await index.upsert(SearchRecord(
                libraryID: library.id, relativePath: "Large.md", revision: wholeRevision,
                title: "Large", headings: [], body: "Heading tailone", outboundLinks: []
            ))
            _ = try await index.syncLibrary(library, snapshot: first)
            let revisions = try await index.indexedRevisions(for: library.id)
            let excerptRevision = try #require(revisions["Large.md"])
            #expect(excerptRevision != wholeRevision)
            let opening = try await index.search("Heading", in: [library])
            #expect(opening.map(\.relativePath) == ["Large.md"])
            #expect(opening.map(\.revision) == [excerptRevision])
            #expect(try await index.search("tailone", in: [library]).isEmpty)

            let reopened = try SearchIndex(databaseURL: database)
            let reads = Mutex(0)
            await reopened.observeSyncForTesting { event in
                if case .read = event { reads.withLock { $0 += 1 } }
            }
            _ = try await reopened.syncLibrary(library, snapshot: first)
            let supported = first.documents.values.first?.fileVersion?.hasWriteGeneration == true
            #expect(reads.withLock { $0 } == (supported ? 0 : 1))
            try writeUTF8("Heading\n" + padding + "tailtwo", to: "Large.md", in: root)
            let next = try await scanner.scanSnapshot(for: library).get()
            let updated = try await reopened.syncLibrary(library, snapshot: next)
            #expect(updated.unchangedCount == 1)
            #expect(try await reopened.indexedRevisions(for: library.id) == revisions)
            _ = try await reopened.syncLibrary(library, snapshot: next)
            #expect(reads.withLock { $0 } == (supported ? 1 : 3))
        }
    }

    @Test func `sync handles oversized and invalid UTF 8 files safely`() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("Mixed", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)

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

    @Test func `exclusions and custom revision provider work across sync operations`() async throws {
        #expect(LibraryFileSystem.isPathExcluded(relativePath: ".hidden/note.md", exclusions: []))
        #expect(LibraryFileSystem.isPathExcluded(relativePath: "docs/.secret.md", exclusions: []))
        #expect(LibraryFileSystem.isPathExcluded(relativePath: "docs/private/spec.md", exclusions: ["docs/private"]))
        #expect(LibraryFileSystem.isPathExcluded(relativePath: "docs/secret.md", exclusions: ["secret.md"]))
        #expect(!LibraryFileSystem.isPathExcluded(relativePath: "docs/public/spec.md", exclusions: ["docs/private", "secret.md"]))

        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("CustomRev", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)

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
            #expect(rev == "custom:docs/public.md:\("# Public Note\n\nVisible text.\n".utf8.count)")

            let edited = "# Public Note\n\nA longer visible text.\n"
            try writeUTF8(edited, to: "docs/public.md", in: libRoot)
            #expect(try await index.syncDocument(relativePath: "docs/public.md", in: library, revisionProvider: customRev))
            let updated = try await index.indexedRevision(libraryID: library.id, relativePath: "docs/public.md")
            #expect(updated == "custom:docs/public.md:\(edited.utf8.count)")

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

    // MARK: - Incremental Backlink Convergence Without Editing Referring Documents

    private func assertConvergesWithCleanRebuild(
        incrementalIndex: SearchIndex,
        library: LibraryRecord,
        workspace: URL,
        targetPaths: [String]
    ) async throws {
        let cleanDBURL = workspace.appendingPathComponent("clean-\(UUID().uuidString).sqlite", isDirectory: false)
        let cleanIndex = try SearchIndex(databaseURL: cleanDBURL)
        _ = try await cleanIndex.rebuild(libraries: [library])

        #expect(try await incrementalIndex.documentCount(for: library.id) == cleanIndex.documentCount(for: library.id))
        #expect(try await incrementalIndex.indexedRevisions(for: library.id) == cleanIndex.indexedRevisions(for: library.id))
        for target in targetPaths {
            let incBacklinks = try await incrementalIndex.backlinks(
                libraryID: library.id,
                relativePath: target,
                allowedLibraryIDs: [library.id]
            )
            let cleanBacklinks = try await cleanIndex.backlinks(
                libraryID: library.id,
                relativePath: target,
                allowedLibraryIDs: [library.id]
            )
            #expect(incBacklinks == cleanBacklinks, "Backlinks mismatch for target \(target)")
        }
    }

    @Test func `incremental backlinks converge across appear disappear move exclude reinclude without source edit`() async throws {
        try await withTempWorkspace { workspace in
            let libRoot = workspace.appendingPathComponent("Vault", isDirectory: true)
            let outsideRoot = workspace.appendingPathComponent("Outside", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)

            _ = try writeUTF8("# Outside Secret\n", to: "secret.md", in: outsideRoot)

            // Referring Markdown & HTML docs link to targets that do NOT exist yet (or are excluded).
            try writeUTF8(
                """
                # Referring Markdown

                Links to [Later](../later.md#overview), [Implicit](./topic),
                [Moved](../moved/dest.md), [Spaced](My%20Guide.md),
                [Draft](../drafts/spec.md), and [Escape](../../Outside/secret.md).
                """,
                to: "notes/ref-md.md",
                in: libRoot
            )
            _ = try writeUTF8(
                """
                <!DOCTYPE html>
                <html><head><title>Referring HTML</title></head><body>
                  <p><a href="../later.md#top">Later</a>
                     <a href="../moved/dest.md">Moved</a>
                     <a href="../drafts/spec.md">Draft</a>
                     <a href="../../Outside/secret.md">Escape</a></p>
                </body></html>
                """,
                to: "reports/ref-html.html",
                in: libRoot
            )
            _ = try writeUTF8("# Unrelated\n\nNo links here.\n", to: "notes/unrelated.md", in: libRoot)
            _ = try writeUTF8("# Draft Spec\n\nStarts excluded.\n", to: "drafts/spec.md", in: libRoot)

            var library = LibraryRecord(
                displayName: "Vault",
                rootPath: libRoot.path,
                exclusions: LibraryRecord.defaultExclusions + ["drafts"]
            )
            let monitoredTargets = [
                "later.md",
                "notes/topic.md",
                "notes/topic.markdown",
                "moved/dest.md",
                "notes/My Guide.md",
                "drafts/spec.md",
                "secret.md"
            ]

            let index = try SearchIndex(databaseURL: dbURL)

            // Exclusions change below, so pass the current library to each clean rebuild.
            func checkConvergence(_ library: LibraryRecord) async throws {
                try await assertConvergesWithCleanRebuild(
                    incrementalIndex: index, library: library, workspace: workspace, targetPaths: monitoredTargets
                )
            }

            // 1. Initial sync: targets missing or excluded -> zero backlinks.
            let initial = try await index.syncLibrary(library)
            #expect(initial.indexedCount == 3)
            for target in monitoredTargets {
                #expect(try await index.backlinks(libraryID: library.id, relativePath: target, allowedLibraryIDs: [library.id]).isEmpty)
            }
            for source in ["notes/ref-md.md", "reports/ref-html.html"] {
                let id = DocumentID(libraryID: library.id, relativePath: source)
                #expect(SearchLinkResolver.candidateTargets(forHref: "../../Outside/secret.md", from: id, in: library).isEmpty)
            }
            try await checkConvergence(library)

            // 2. Targets appear later WITHOUT editing referring Markdown or HTML documents.
            _ = try writeUTF8("# Later Target\n", to: "later.md", in: libRoot)
            _ = try writeUTF8("# Topic Markdown\n", to: "notes/topic.markdown", in: libRoot)
            _ = try writeUTF8("# My Guide\n", to: "notes/My Guide.md", in: libRoot)

            let afterAppear = try await index.syncLibrary(library)
            #expect(afterAppear.indexedCount == 3)
            #expect(afterAppear.unchangedCount == 3)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "later.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["notes/ref-md.md", "reports/ref-html.html"])
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "notes/topic.markdown", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["notes/ref-md.md"])
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "notes/My Guide.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["notes/ref-md.md"])
            try await checkConvergence(library)

            // 3. Implicit extension precedence: creating `topic.md` overrides `topic.markdown`,
            //    and deleting `topic.md` falls back to `topic.markdown` via single-file syncDocument.
            _ = try writeUTF8("# Topic MD\n", to: "notes/topic.md", in: libRoot)
            #expect(try await index.syncDocument(relativePath: "notes/topic.md", in: library) == true)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "notes/topic.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["notes/ref-md.md"])
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "notes/topic.markdown", allowedLibraryIDs: [library.id]).isEmpty)
            try await checkConvergence(library)

            try FileManager.default.removeItem(at: libRoot.appendingPathComponent("notes/topic.md"))
            #expect(try await index.syncDocument(relativePath: "notes/topic.md", in: library) == false)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "notes/topic.md", allowedLibraryIDs: [library.id]).isEmpty)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "notes/topic.markdown", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["notes/ref-md.md"])
            try await checkConvergence(library)

            // 4. Target moves from `later.md` to `moved/dest.md` WITHOUT editing referring docs.
            let movedDir = libRoot.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.createDirectory(at: movedDir, withIntermediateDirectories: true)
            try FileManager.default.moveItem(
                at: libRoot.appendingPathComponent("later.md"),
                to: movedDir.appendingPathComponent("dest.md")
            )
            let afterMove = try await index.syncLibrary(library)
            #expect(afterMove.deletedCount == 1)
            #expect(afterMove.indexedCount == 1)
            #expect(afterMove.unchangedCount == 5)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "later.md", allowedLibraryIDs: [library.id]).isEmpty)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "moved/dest.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["notes/ref-md.md", "reports/ref-html.html"])
            try await checkConvergence(library)

            // 5. Reinclude `drafts` and sync ONLY `drafts/spec.md`. Both referring documents have lost their
            //    links on disk and `notes/ref-md.md` is chmod 000, so rereading either one would drop a backlink.
            library.exclusions.removeAll { $0 == "drafts" }
            let referrers = ["notes/ref-md.md", "reports/ref-html.html"]
            let revisionsBefore = try await index.indexedRevisions(for: library.id)
            let originals = try referrers.map { try Data(contentsOf: libRoot.appendingPathComponent($0)) }
            for path in referrers { try writeUTF8("No links", to: path, in: libRoot) }
            let refMDURL = libRoot.appendingPathComponent(referrers[0])
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: refMDURL.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: refMDURL.path) }

            let revisionCallCount = Mutex(0)
            let updatedDraft = try await index.syncDocument(
                relativePath: "drafts/spec.md",
                in: library,
                revisionProvider: { _, data in
                    revisionCallCount.withLock { $0 += 1 }
                    return DocumentRevisionHasher.sha256Hex(data: data)
                }
            )
            #expect(updatedDraft == true)
            #expect(revisionCallCount.withLock { $0 } == 1)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "drafts/spec.md", allowedLibraryIDs: [library.id]).map(\.relativePath) == ["notes/ref-md.md", "reports/ref-html.html"])

            let revisionsAfter = try await index.indexedRevisions(for: library.id)
            for path in referrers {
                let before = try #require(revisionsBefore[path])
                #expect(revisionsAfter[path] == before)
            }

            // Restore permissions and contents before clean rebuild comparison.
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: refMDURL.path)
            for (path, data) in zip(referrers, originals) { try writeBytes(data, to: path, in: libRoot) }
            try await checkConvergence(library)

            // 6. Exclude `drafts` again -> backlinks disappear without editing referring docs.
            library.exclusions.append("drafts")
            let afterReExclude = try await index.syncLibrary(library)
            #expect(afterReExclude.deletedCount == 1)
            #expect(afterReExclude.indexedCount == 0)
            #expect(afterReExclude.unchangedCount == 6)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "drafts/spec.md", allowedLibraryIDs: [library.id]).isEmpty)
            try await checkConvergence(library)

            // 7. Target disappears completely -> backlinks removed without editing referring docs.
            try FileManager.default.removeItem(at: movedDir.appendingPathComponent("dest.md"))
            let afterDelete = try await index.syncLibrary(library)
            #expect(afterDelete.deletedCount == 1)
            #expect(afterDelete.indexedCount == 0)
            #expect(try await index.backlinks(libraryID: library.id, relativePath: "moved/dest.md", allowedLibraryIDs: [library.id]).isEmpty)
            try await checkConvergence(library)
        }
    }

    @Test func `incremental backlinks stay isolated across libraries with identical paths`() async throws {
        try await withTempWorkspace { workspace in
            let libARoot = workspace.appendingPathComponent("LibA", isDirectory: true)
            let libBRoot = workspace.appendingPathComponent("LibB", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)

            _ = try writeUTF8("# Source A\n\nSee [Shared](../shared.md).\n", to: "notes/source.md", in: libARoot)
            _ = try writeUTF8("# Source B\n\nSee [Shared](../shared.md).\n", to: "notes/source.md", in: libBRoot)

            let libA = LibraryRecord(displayName: "LibA", rootPath: libARoot.path)
            let libB = LibraryRecord(displayName: "LibB", rootPath: libBRoot.path)
            let index = try SearchIndex(databaseURL: dbURL)

            _ = try await index.syncLibrary(libA)
            _ = try await index.syncLibrary(libB)
            #expect(try await index.backlinks(libraryID: libA.id, relativePath: "shared.md", allowedLibraryIDs: [libA.id, libB.id]).isEmpty)
            #expect(try await index.backlinks(libraryID: libB.id, relativePath: "shared.md", allowedLibraryIDs: [libA.id, libB.id]).isEmpty)

            _ = try writeUTF8("# Shared A\n", to: "shared.md", in: libARoot)
            _ = try await index.syncDocument(relativePath: "shared.md", in: libA)
            #expect(try await index.backlinks(libraryID: libA.id, relativePath: "shared.md", allowedLibraryIDs: [libA.id, libB.id]).map(\.libraryID) == [libA.id])
            #expect(try await index.backlinks(libraryID: libB.id, relativePath: "shared.md", allowedLibraryIDs: [libA.id, libB.id]).isEmpty)

            _ = try writeUTF8("# Shared B\n", to: "shared.md", in: libBRoot)
            _ = try await index.syncLibrary(libB)
            try FileManager.default.removeItem(at: libARoot.appendingPathComponent("shared.md"))
            _ = try await index.syncLibrary(libA)

            #expect(try await index.backlinks(libraryID: libA.id, relativePath: "shared.md", allowedLibraryIDs: [libA.id, libB.id]).isEmpty)
            #expect(try await index.backlinks(libraryID: libB.id, relativePath: "shared.md", allowedLibraryIDs: [libA.id, libB.id]).map(\.libraryID) == [libB.id])
        }
    }

    // MARK: - Streaming Disk Rebuild Atomicity

    @Test func `streaming disk rebuild replaces atomically and rolls back on mid rebuild failure`() async throws {
        try await withTempWorkspace { workspace in
            let libARoot = workspace.appendingPathComponent("Alpha", isDirectory: true)
            let libBRoot = workspace.appendingPathComponent("Beta", isDirectory: true)
            let dbURL = workspace.appendingPathComponent("cache/search.sqlite", isDirectory: false)

            _ = try writeUTF8("# Alpha Anchor\n\nSee [Target](alpha-target.md) and [Later](future.md).\n", to: "alpha.md", in: libARoot)
            _ = try writeUTF8("# Alpha Target\n\nOriginal baseline content.\n", to: "alpha-target.md", in: libARoot)

            let libA = LibraryRecord(displayName: "Alpha", rootPath: libARoot.path)
            let libB = LibraryRecord(displayName: "Beta", rootPath: libBRoot.path)

            let index = try SearchIndex(databaseURL: dbURL)
            let initialRebuild = try await index.rebuild(libraries: [libA])
            #expect(initialRebuild.totalIndexedDocuments == 2)
            let baseline = try await index.indexedRevisions(for: libA.id)
            #expect(baseline.count == 2)

            // Alpha is rebuilt before Beta fails. Its edits must not survive on their own.
            _ = try writeUTF8("# Alpha Anchor\n\nSee [Later](future.md).\n", to: "alpha.md", in: libARoot)
            _ = try writeUTF8("# Alpha Target\n\nRevised replacement content.\n", to: "alpha-target.md", in: libARoot)

            // Create a larger multi-document second library where a later document triggers a SQLite abort.
            _ = try writeUTF8("# Fail Target\n", to: "fail-target.md", in: libBRoot)
            for i in 0..<30 {
                let name = String(format: "doc-%02d.md", i)
                _ = try writeUTF8("# Beta Doc \(i)\n\nStreaming body payload \(i).\n", to: name, in: libBRoot)
            }
            _ = try writeUTF8("# Trigger Doc\n\nLinks to [Fail](fail-target.md).\n", to: "zz-trigger.md", in: libBRoot)

            // Inject a trigger that aborts mid-rebuild when inserting the link to `fail-target.md`.
            var connection: OpaquePointer?
            let openResult = sqlite3_open(dbURL.path, &connection)
            defer { if let connection { sqlite3_close(connection) } }
            try #require(openResult == SQLITE_OK)
            let createTrigger = """
            CREATE TRIGGER fail_mid_rebuild BEFORE INSERT ON links WHEN new.target = 'fail-target.md'
            BEGIN SELECT RAISE(ABORT, 'simulated mid-rebuild failure'); END
            """
            try #require(sqlite3_exec(connection, createTrigger, nil, nil, nil) == SQLITE_OK)

            do {
                _ = try await index.rebuild(libraries: [libA, libB])
                Issue.record("Expected the trigger to abort the rebuild")
            } catch let error as SearchDatabaseError {
                #expect(error.code & 0xFF == SQLITE_CONSTRAINT)
                #expect(error.message.contains("simulated mid-rebuild failure"))
            }

            // Entire previous index (documents, FTS terms, backlinks, and candidate links) must be intact.
            #expect(try await index.documentCount() == 2)
            #expect(try await index.indexedRevisions(for: libA.id) == baseline)
            #expect(try await index.search("Revised replacement content", allowedLibraryIDs: [libA.id, libB.id]).isEmpty)
            #expect(try await index.search("Original baseline content", allowedLibraryIDs: [libA.id, libB.id]).map(\.relativePath) == ["alpha-target.md"])
            #expect(try await index.search("Streaming body payload", allowedLibraryIDs: [libA.id, libB.id]).isEmpty)
            #expect(try await index.backlinks(libraryID: libA.id, relativePath: "alpha-target.md", allowedLibraryIDs: [libA.id]).map(\.relativePath) == ["alpha.md"])

            // Candidate links preserved across rollback also still converge when `future.md` appears!
            _ = try writeUTF8("# Future Target\n", to: "future.md", in: libARoot)
            _ = try await index.syncDocument(relativePath: "future.md", in: libA)
            #expect(try await index.backlinks(libraryID: libA.id, relativePath: "future.md", allowedLibraryIDs: [libA.id]).map(\.relativePath) == ["alpha.md"])

            // Dropping the trigger lets streaming rebuild complete cleanly across all libraries.
            try #require(sqlite3_exec(connection, "DROP TRIGGER fail_mid_rebuild", nil, nil, nil) == SQLITE_OK)
            let fullRebuild = try await index.rebuild(libraries: [libA, libB])
            #expect(fullRebuild.totalIndexedDocuments == 35)
            #expect(try await index.documentCount(for: libA.id) == 3)
            #expect(try await index.documentCount(for: libB.id) == 32)
            #expect(try await index.search("Original baseline content", allowedLibraryIDs: [libA.id]).isEmpty)
            #expect(try await index.search("Revised replacement content", allowedLibraryIDs: [libA.id]).map(\.relativePath) == ["alpha-target.md"])
            #expect(try await index.backlinks(libraryID: libA.id, relativePath: "alpha-target.md", allowedLibraryIDs: [libA.id]).isEmpty)
            #expect(try await index.backlinks(libraryID: libB.id, relativePath: "fail-target.md", allowedLibraryIDs: [libB.id]).map(\.relativePath) == ["zz-trigger.md"])
            #expect(try await index.integrityCheck() == true)
        }
    }
}
