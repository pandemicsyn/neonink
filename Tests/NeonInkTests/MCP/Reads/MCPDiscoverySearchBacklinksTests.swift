import Darwin
import Foundation
import NeonInkCore
import Synchronization
import XCTest

final class MCPDiscoverySearchBacklinksTests: XCTestCase {
    // MARK: - Discovery, Prefix Filtering, Format Filtering & Pagination

    func testListDocumentsMultiLibraryFiltersAndPagination() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Beta", isDirectory: true)

        try writeUTF8("# Doc A1\n", to: "docs/a1.md", in: rootA)
        try writeUTF8("# Doc A2\n", to: "docs/sub/a2.md", in: rootA)
        try writeUTF8("# Extra\n", to: "docs-extra/x.md", in: rootA)
        try writeUTF8("<html><title>Bench</title><body>OK</body></html>", to: "reports/bench.html", in: rootA)
        try writeUTF8("# Beta\n", to: "notes.md", in: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)

        // Path prefix respects exact directory boundaries (`docs` does NOT match `docs-extra`)
        let docsOnly = try MCPReadService.listDocuments(in: [libA, libB], pathPrefix: "docs/")
        XCTAssertEqual(docsOnly.totalCount, 2)
        XCTAssertFalse(docsOnly.hasMore)
        XCTAssertEqual(docsOnly.documents.map(\.path), ["docs/a1.md", "docs/sub/a2.md"])
        XCTAssertEqual(docsOnly.documents.map(\.revision), [sha256("# Doc A1\n"), sha256("# Doc A2\n")])

        let tail = try MCPReadService.listDocuments(in: [libA], pathPrefix: "docs/", limit: .max, offset: 1)
        XCTAssertEqual(tail.documents, Array(docsOnly.documents.suffix(1)))
        XCTAssertFalse(tail.hasMore)

        // Format filter
        let htmlOnly = try MCPReadService.listDocuments(in: [libA, libB], format: .html, includeRevisions: false)
        XCTAssertEqual(htmlOnly.documents.map(\.path), ["reports/bench.html"])
        XCTAssertNil(htmlOnly.documents.first?.revision)

        // Pagination across both libraries
        let page1 = try MCPReadService.listDocuments(in: [libA, libB], limit: 2, offset: 0)
        XCTAssertEqual(page1.totalCount, 5)
        XCTAssertEqual(page1.documents.count, 2)
        XCTAssertTrue(page1.hasMore)

        let page2 = try MCPReadService.listDocuments(in: [libA, libB], limit: 2, offset: 2)
        XCTAssertEqual(page2.documents.count, 2)
        XCTAssertTrue(page2.hasMore)

        let page3 = try MCPReadService.listDocuments(in: [libA, libB], limit: 2, offset: 4)
        XCTAssertEqual(page3.documents.count, 1)
        XCTAssertFalse(page3.hasMore)

        let pagedIDs = (page1.documents + page2.documents + page3.documents).map { DocumentID(libraryID: $0.libraryID, relativePath: $0.path) }
        let alpha = ["docs-extra/x.md", "docs/a1.md", "docs/sub/a2.md", "reports/bench.html"].map { DocumentID(libraryID: libA.id, relativePath: $0) }
        let beta = [DocumentID(libraryID: libB.id, relativePath: "notes.md")]
        XCTAssertEqual(pagedIDs, libA.id.uuidString < libB.id.uuidString ? alpha + beta : beta + alpha)
        let reversed = try MCPReadService.listDocuments(in: [libB, libA])
        XCTAssertEqual(reversed.documents.map { DocumentID(libraryID: $0.libraryID, relativePath: $0.path) }, pagedIDs)
    }

    func testListingUsesMetadataFromTheHashedFile() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("Old", to: "Plan.md", in: root)
        let replacement = Data("A longer revision".utf8)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let changed = Mutex(false)
        let drive = ICloudDrive { url in
            if url.lastPathComponent == "Plan.md", changed.withLock({ flag in
                defer { flag = true }
                return !flag
            }) {
                do {
                    try replacement.write(to: url)
                    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
                } catch { XCTFail("Fixture update failed: \(error)") }
            }
            return ICloudMetadata(isUbiquitous: false, availability: .local)
        }
        let page = try ICloudDrive.$current.withValue(drive) { try MCPReadService.listDocuments(in: [library]) }
        let row = try XCTUnwrap(page.documents.first)
        XCTAssertEqual(row.revision, DocumentRevisionHasher.sha256Hex(data: replacement))
        XCTAssertEqual(row.byteCount, Int64(replacement.count))
        XCTAssertEqual(row.modifiedAt, date)
    }

    func testSearchSectionContainsTheMatchingLineEvenWhenALaterHeadingMatches() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("# Intro\nrollback plan example\n# Rollback Plan\nOther text", to: "Plan.md", in: root)
        let hit = try XCTUnwrap(MCPReadService.search(query: "rollback plan", in: [library]).hits.first)
        XCTAssertEqual(hit.line, 2)
        XCTAssertEqual(hit.snippet, "rollback plan example")
        let section = try MCPReadService.readSection(library: library, path: hit.path, sectionID: XCTUnwrap(hit.sectionID))
        XCTAssertTrue(section.content.contains(hit.snippet))
    }

    func testUnparsedTaskFiltersReportIncompleteForBothPolarities() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let task = "- [ ] Print\n"
        try writeUTF8(task, to: "Small.md", in: root)
        try writeUTF8(task + String(repeating: "x", count: 2 * 1024 * 1024), to: "Large.md", in: root)
        for query in ["has:task", "-has:task"] {
            let result = try MCPReadService.search(query: query, in: [library])
            XCTAssertTrue(result.incomplete)
            XCTAssertEqual(result.hits.map(\.path), query == "has:task" ? ["Small.md"] : [])
        }
    }

    func testQuotedSourceAndNumericTagParents() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let libraries = [LibraryRecord(displayName: "Notes", rootPath: root.path)]
        try writeUTF8(#"{"status": "draft"} class="note" #2024/trip"#, to: "source.md", in: root)
        try writeUTF8("status: draft class=note #2024", to: "other.md", in: root)
        for query in [#""status": "draft""#, #"class="note""#, "tag:2024/trip"] {
            XCTAssertEqual(try MCPReadService.search(query: query, in: libraries).hits.map(\.path), ["source.md"])
        }
        XCTAssertEqual(try MCPReadService.listTags(in: libraries).tags, [.init(path: "2024/trip", documentCount: 1)])
    }

    func testSearchDecodesBeforeIncompleteFlagWasAdded() throws {
        let decoder = JSONDecoder()
        let response = try decoder.decode(MCPSearchResponse.self, from: Data(#"{"query":"text","matches":[],"truncated":false}"#.utf8))
        XCTAssertFalse(response.incomplete)
        let result = try decoder.decode(MCPSearchResult.self, from: Data(#"{"query":"text","hits":[],"total_matches":0,"truncated":false}"#.utf8))
        XCTAssertFalse(result.incomplete)
    }

    func testContentFiltersStayWithinPinnedSearchScope() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["Trips/Private"])
        let other = LibraryRecord(displayName: "Other", rootPath: workspace.appendingPathComponent("Other").path)
        let time = try SearchTime(now: Date("2026-12-26T18:00:00Z", strategy: .iso8601),
                                  calendar: Calendar(identifier: .gregorian), timeZone: .gmt)
        let text = "#travel/film blue hour\n\n- [ ] Print\n\n![[missing.jpg]]"
        for (folder, path) in [(root, "Trips/One.md"), (root, "Trips/Private/Secret.md"),
                               (root, "Elsewhere/Two.md"), (other.rootURL, "Trips/Other.md")] {
            let file = try writeUTF8(text, to: path, in: folder)
            try FileManager.default.setAttributes([.modificationDate: time.now], ofItemAtPath: file.path)
        }
        try writeUTF8("has:task", to: "Trips/Literal.md", in: root)
        func paths(_ query: String) throws -> [String] {
            try MCPReadService.search(query: query, in: [library, other], libraryID: library.id,
                                      pathPrefix: "Trips", time: time).hits.map(\.path)
        }
        XCTAssertEqual(try paths("tag:travel has:task has:attachment modified:today blue hour"), ["Trips/One.md"])
        XCTAssertEqual(try paths("has:task"), ["Trips/One.md"])
        XCTAssertEqual(try paths("-has:task -has:attachment"), ["Trips/Literal.md"])
        XCTAssertEqual(try paths(#""has:task""#), ["Trips/Literal.md"])
        XCTAssertEqual(try paths("modified:yesterday has:task"), [])
    }

    func testNestedTagsAndSearchUseLiveMetadata() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["Private"])
        try writeUTF8("""
        ---
        tags: [Travel/Iceland, Travel, travel/ICELAND, invalid//tag, "123"]
        aliases: ["North\\u0073tar"]
        ---
        # Aurora
        Blue hour #Travel/Norway #Photo
        """, to: "Trips/one.md", in: root)
        try writeUTF8("Blue hour #travel/Iceland #archived/2024", to: "Trips/two.markdown", in: root)
        try writeUTF8("tag:travel blue hour `#travel` [#photo](url) #bad//tag #123", to: "literal.md", in: root)
        try writeUTF8("<title>Blue hour</title><p>#travel</p>", to: "report.html", in: root)
        for path in ["Private/hidden.md", ".hidden.md", "Archive.app/secret.md"] {
            try writeUTF8("#secret", to: path, in: root)
        }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.md"),
                                                   withDestinationURL: root.appendingPathComponent("Private/hidden.md"))
        let hidden = try writeUTF8("#secret", to: "hidden.md", in: root)
        try writeUTF8("#secret", to: "hidden-folder/note.md", in: root)
        for url in [hidden, root.appendingPathComponent("hidden-folder")] {
            XCTAssertEqual(chflags(url.path, UInt32(UF_HIDDEN)), 0)
        }
        let result = try MCPReadService.listTags(in: [library, library])
        XCTAssertEqual(result.tags.map(\.path), ["archived", "archived/2024", "photo", "travel", "travel/iceland", "travel/norway"])
        XCTAssertEqual(result.tags.map(\.documentCount), [1, 1, 1, 2, 2, 1])
        XCTAssertFalse(result.incomplete)
        let page = try MCPReadService.listTags(in: [library], prefix: "#TRa", limit: 1, offset: 1)
        XCTAssertEqual(page.tags, [.init(path: "travel/iceland", documentCount: 2)])
        XCTAssertEqual(page.totalCount, 3)
        XCTAssertTrue(page.truncated)
        XCTAssertFalse(try MCPReadService.listTags(in: [library], offset: 100_000).truncated)

        func paths(_ query: String) throws -> [String] {
            try MCPReadService.search(query: query, in: [library]).hits.map(\.path).sorted()
        }
        XCTAssertEqual(try paths("tag:TRAVEL tag:photo"), ["Trips/one.md"])
        XCTAssertEqual(try paths("tag:travel -tag:archived \"blue hour\""), ["Trips/one.md"])
        XCTAssertEqual(try paths("tag:travel Northstar"), ["Trips/one.md"])
        XCTAssertEqual(try paths("is:untagged"), ["literal.md", "report.html"])
        XCTAssertEqual(try paths("-tag:travel blue"), ["literal.md", "report.html"])
        XCTAssertEqual(try paths("\"tag:travel\""), ["literal.md"])
        XCTAssertEqual(try paths("tag:travel is:untagged"), [])
        XCTAssertEqual(try paths("tag:secret"), [])
        let hit = try XCTUnwrap(MCPReadService.search(query: "tag:photo", in: [library]).hits.first)
        XCTAssertNil(hit.line)
        XCTAssertNil(hit.sectionID)
        XCTAssertTrue(hit.snippet.isEmpty)
        XCTAssertEqual(hit.revision, try MCPReadService.readRaw(library: library, path: hit.path).revision)
        try writeUTF8("# Replacement", to: hit.path, in: root)
        XCTAssertEqual(try paths("tag:photo"), [])
        XCTAssertEqual(try MCPReadService.listTags(in: [library], prefix: "travel/").tags, [.init(path: "travel/iceland", documentCount: 1)])
    }

    func testDiscoveryBatchesKeepSearchAndBacklinksInOrderAndUseLateAliases() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        // Cross a 128-file batch with tied scores, mixed file sizes and a target in the last batch.
        let paths = (0..<140).map { String(format: "Log%03d.md", $0) }
        for (index, path) in paths.enumerated().reversed() {
            let body = String(repeating: "Windy. ", count: index % 13)
            try writeUTF8("# Trip\n\n\(body)[[North light]] and [[North light#Sky]] #sky/dawn", to: path, in: root)
        }
        let target = "Station.md"
        try writeUTF8("---\naliases: [North light]\n---\n# Station\n\n## Sky", to: target, in: root)
        let tags = try MCPReadService.listTags(in: [library])
        XCTAssertFalse(tags.incomplete)
        XCTAssertEqual(tags.tags.map(\.path), ["sky", "sky/dawn"])
        XCTAssertEqual(tags.tags.map(\.documentCount), [140, 140])

        let query = try MCPReadService.search(query: "tag:sky", in: [library], limit: 130)
        XCTAssertFalse(query.incomplete)
        XCTAssertTrue(query.truncated)
        XCTAssertEqual(query.totalMatches, paths.count)
        XCTAssertEqual(query.hits.map(\.path), Array(paths.prefix(130)))

        let page = try MCPReadService.backlinks(library: library, path: target, limit: 130)
        XCTAssertEqual(page.totalCount, paths.count)
        XCTAssertTrue(page.truncated)
        XCTAssertTrue(page.incomplete)
        XCTAssertEqual(page.backlinks.map(\.path), Array(paths.prefix(130)))
        let all = try MCPReadService.backlinks(library: library, path: target, limit: 200)
        XCTAssertFalse(all.incomplete)
        XCTAssertFalse(all.truncated)
        XCTAssertEqual(all.backlinks.map(\.path), paths)
        XCTAssertTrue(all.backlinks.allSatisfy { $0.references.map(\.line) == [3, 3] })
        XCTAssertEqual(Array(all.backlinks.prefix(130)), page.backlinks)

        // Both batches must honor the caller's provider, even on worker threads.
        let drive = ICloudDrive(metadata: { url in
            let offline = url.lastPathComponent == paths[2] || url.lastPathComponent == paths[134]
            return ICloudMetadata(isUbiquitous: true, availability: offline ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Unexpected download") })
        try ICloudDrive.$current.withValue(drive) {
            let local = paths.filter { $0 != paths[2] && $0 != paths[134] }
            let counts = try MCPReadService.listTags(in: [library])
            XCTAssertTrue(counts.incomplete)
            XCTAssertEqual(counts.tags.map(\.documentCount), [138, 138])
            let hits = try MCPReadService.search(query: "tag:sky", in: [library], limit: 200)
            XCTAssertTrue(hits.incomplete)
            XCTAssertEqual(hits.hits.map(\.path), local)
            let links = try MCPReadService.backlinks(library: library, path: target, limit: 200)
            XCTAssertTrue(links.incomplete)
            XCTAssertFalse(links.truncated)
            XCTAssertEqual(links.backlinks.map(\.path), local)
        }
    }

    @MainActor
    func testCancelledDiscoveryThrowsInsteadOfReturningAPartialPage() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("#sky", to: "Morning.md", in: root)
        for revisions in [true, false] {
            let listing = Task { @MainActor in try MCPReadService.listDocuments(in: [library], includeRevisions: revisions) }
            listing.cancel()
            do {
                _ = try await listing.value
                XCTFail("A cancelled listing should not return results.")
            } catch is CancellationError {}
        }
        let request = Task { @MainActor in try MCPReadService.listTags(in: [library]) }
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("A cancelled scan should not return results.")
        } catch is CancellationError {}
    }

    func testIncompleteIsScopedToRelevantFilesAndIndependentOfPagination() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("#a #b", to: "local/one.md", in: root)
        try writeUTF8("#a", to: "local/two.md", in: root)
        try writeUTF8("#never", to: "remote.html", in: root)
        try writeUTF8("#secret", to: "remote.md", in: root)
        let drive = ICloudDrive(metadata: { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent.hasPrefix("remote.") ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Unexpected download") })
        try ICloudDrive.$current.withValue(drive) {
            let page = try MCPReadService.listTags(in: [library], limit: 1)
            XCTAssertTrue(page.incomplete)
            XCTAssertTrue(page.truncated)
            XCTAssertEqual(page.totalCount, 2)
            let search = try MCPReadService.search(query: "tag:a", in: [library], limit: 1)
            XCTAssertTrue(search.incomplete)
            XCTAssertTrue(search.truncated)
            XCTAssertFalse(try MCPReadService.search(query: "tag:a", in: [library], pathPrefix: "local").incomplete)
            try FileManager.default.removeItem(at: root.appendingPathComponent("remote.md"))
            XCTAssertFalse(try MCPReadService.listTags(in: [library]).incomplete)
            XCTAssertFalse(try MCPReadService.search(query: "tag:a", in: [library]).incomplete)
            XCTAssertTrue(try MCPReadService.search(query: "is:untagged", in: [library], format: .html).incomplete)
        }
        // Check the size limit on readable files before adding one that is unreadable at any size.
        XCTAssertFalse(try MCPReadService.search(query: "nothing", in: [library], pathPrefix: "local").incomplete)
        XCTAssertTrue(try MCPReadService.search(query: "nothing", in: [library], pathPrefix: "local", maxFileBytes: 1).incomplete)
        try Data([0xFF]).write(to: root.appendingPathComponent("bad.md"))
        let tags = try MCPReadService.listTags(in: [library])
        XCTAssertTrue(tags.incomplete)
        XCTAssertFalse(tags.truncated)
    }

    // MARK: - Live Search (No Stale Cache, Section IDs, Script-Free HTML, Unicode)

    func testLiveSearchReflectsDiskImmediatelyReturnsValidSectionIDsAndIgnoresHTMLScripts() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Workspace", isDirectory: true)

        let planV1 = """
        # Migration Plan

        ## Rollback Steps
        Restore the café snapshot and verify checkpoint checksums.
        """
        try writeUTF8(planV1, to: "plan.md", in: root)

        let reportHTML = """
        <!doctype html>
        <html>
        <head>
            <title>Latency Benchmark</title>
            <style>.hidden-css { content: "ScriptSecretToken"; }</style>
            <script>const secret = "ScriptSecretToken";</script>
        </head>
        <body>
            <!-- ScriptSecretToken in comment -->
            <template><p>ScriptSecretToken in template</p></template>
            <h1>Throughput Summary</h1>
            <p>Checkpoint checksums passed at 99.9% &amp; zero regressions.</p>
        </body>
        </html>
        """
        try writeUTF8(reportHTML, to: "report.html", in: root)

        let library = LibraryRecord(displayName: "Workspace", rootPath: root.path)

        // 1. Search finds both Markdown and visible HTML text; returns valid revision-bound section_id for Markdown
        let hits = try MCPReadService.search(query: "checkpoint checksums", in: [library])
        XCTAssertEqual(hits.totalMatches, 2)
        XCTAssertFalse(hits.truncated)

        let mdHit = try XCTUnwrap(hits.hits.first(where: { $0.path == "plan.md" }))
        XCTAssertEqual(mdHit.revision, DocumentRevisionHasher.sha256Hex(data: Data(planV1.utf8)))
        XCTAssertEqual(mdHit.matchedHeading, "Rollback Steps")
        let sectionID = try XCTUnwrap(mdHit.sectionID)
        let readBack = try MCPReadService.readSection(library: library, path: "plan.md", sectionID: sectionID)
        XCTAssertTrue(readBack.content.contains("Restore the café snapshot"))

        let htmlHit = try XCTUnwrap(hits.hits.first(where: { $0.path == "report.html" }))
        XCTAssertEqual(htmlHit.title, "Latency Benchmark")
        XCTAssertNil(htmlHit.sectionID)
        XCTAssertTrue(htmlHit.snippet.contains("& zero regressions"))

        // 2. Script/style/comment/template contents in HTML must NEVER match search
        let scriptHits = try MCPReadService.search(query: "ScriptSecretToken", in: [library])
        XCTAssertTrue(scriptHits.hits.isEmpty)

        // 3. Unicode / diacritic-folding search (`cafe` matches `café`)
        let unicodeHits = try MCPReadService.search(query: "cafe snapshot", in: [library])
        XCTAssertEqual(unicodeHits.hits.map(\.path), ["plan.md"])

        // 4. Live updates on disk take effect immediately (no stale cache!)
        let planV2 = "# Migration Plan\n\n## Rollback Steps\nCompletely rewritten recovery procedure.\n"
        try writeUTF8(planV2, to: "plan.md", in: root)

        let staleCheck = try MCPReadService.search(query: "cafe snapshot", in: [library])
        XCTAssertTrue(staleCheck.hits.isEmpty)

        let freshCheck = try MCPReadService.search(query: "rewritten recovery", in: [library])
        XCTAssertEqual(freshCheck.hits.count, 1)
        XCTAssertEqual(freshCheck.hits[0].revision, DocumentRevisionHasher.sha256Hex(data: Data(planV2.utf8)))
    }

    // MARK: - Scoped Backlinks (Markdown + HTML, Code Isolation, No Out-of-Scope/Symlink Leaks)

    func testBacklinksResolveValidInLibraryLinksAndIgnoreCodeExternalExcludedAndSymlinks() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("MainLib", isDirectory: true)
        let otherLibRoot = workspace.appendingPathComponent("OtherLib", isDirectory: true)

        let targetContent = "# Migration Target\n\n## Rollback\nDetails.\n"
        let targetURL = try writeUTF8(targetContent, to: "docs/target.md", in: libRoot)
        try writeUTF8("<html><title>HTML Report</title><body><a href=\"docs/target.md#rollback\">See plan</a></body></html>", to: "report.html", in: libRoot)

        // Valid referring Markdown with relative, extensionless, reference-style, and root-relative links
        let indexContent = """
        # Index

        See [the target](docs/target.md#rollback) and [short link](docs/target) and [ref link][t-ref].
        Also check the [HTML report](report.html).

        [t-ref]: /docs/target.md "Target Title"
        """
        try writeUTF8(indexContent, to: "index.md", in: libRoot)

        // Nested sibling linking via `../docs/target.md`
        let nestedContent = """
        # Nested Note

        Parent ref: [Target](../docs/target.md?view=raw#rollback).
        Self link: [Self](nested.md).
        External: [Web](https://example.com/docs/target.md).
        Escape: [Outside](../../OtherLib/external.md).
        """
        try writeUTF8(nestedContent, to: "notes/nested.md", in: libRoot)

        // Markdown with ONLY code-fenced, inline-code, and HTML-comment links (must NOT appear as backlink)
        let codeOnlyContent = """
        # Code Examples

        Inline code `[fake](docs/target.md)` and ``[also fake](docs/target.md)``.

        ```markdown
        [fenced](docs/target.md)
        ```

            [indented code](docs/target.md)

        <!-- [commented](docs/target.md) -->
        """
        try writeUTF8(codeOnlyContent, to: "code-only.md", in: libRoot)

        // HTML with link ONLY inside `<script>` and comment (must NOT appear as backlink)
        let scriptOnlyHTML = """
        <html><body>
        <script>const html = '<a href="docs/target.md">x</a>';</script>
        <!-- <a href="docs/target.md">comment</a> -->
        <p>No real links.</p>
        </body></html>
        """
        try writeUTF8(scriptOnlyHTML, to: "script-only.html", in: libRoot)

        // Excluded file linking to target (must NOT appear as backlink)
        try writeUTF8("# Excluded\nSee [target](../docs/target.md).\n", to: "node_modules/excluded.md", in: libRoot)

        // Symlinked file inside library pointing to target, and a doc linking only to the symlink
        let symlinkToTarget = libRoot.appendingPathComponent("docs/target-alias.md")
        try FileManager.default.createSymbolicLink(at: symlinkToTarget, withDestinationURL: targetURL)
        try writeUTF8("# Via Alias\nSee [alias](docs/target-alias.md).\n", to: "via-alias.md", in: libRoot)

        // Separate library linking via traversal (must NEVER be scanned or reported)
        try writeUTF8("# Other\nSee [cross](../MainLib/docs/target.md).\n", to: "external.md", in: otherLibRoot)

        let library = LibraryRecord(displayName: "Main", rootPath: libRoot.path)

        // 1. Backlinks to `docs/target.md`
        let result = try MCPReadService.backlinks(library: library, path: "docs/target.md")
        XCTAssertEqual(result.libraryID, library.id)
        XCTAssertEqual(result.path, "docs/target.md")
        XCTAssertEqual(result.revision, DocumentRevisionHasher.sha256Hex(data: Data(targetContent.utf8)))
        XCTAssertEqual(result.totalCount, 3)
        XCTAssertFalse(result.truncated)
        XCTAssertEqual(result.backlinks.map(\.path), ["index.md", "notes/nested.md", "report.html"])

        let indexEntry = try XCTUnwrap(result.backlinks.first(where: { $0.path == "index.md" }))
        XCTAssertEqual(indexEntry.revision, DocumentRevisionHasher.sha256Hex(data: Data(indexContent.utf8)))
        XCTAssertEqual(indexEntry.references.count, 3)
        XCTAssertEqual(indexEntry.references.first?.fragment, "rollback")

        let htmlEntry = try XCTUnwrap(result.backlinks.first(where: { $0.path == "report.html" }))
        XCTAssertEqual(htmlEntry.format, .html)
        XCTAssertEqual(htmlEntry.title, "HTML Report")
        XCTAssertEqual(htmlEntry.references.first?.fragment, "rollback")

        // 2. Backlinks to standalone HTML report `report.html`
        let reportBacklinks = try MCPReadService.backlinks(library: library, path: "report.html")
        XCTAssertEqual(reportBacklinks.backlinks.map(\.path), ["index.md"])
    }

    func testWikiBacklinksUseLiveAliasesAndRequireUniqueTargets() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["Hidden"])
        try writeUTF8("---\naliases: [Map, Shared, Cover.png]\n---\n# Plan", to: "Notes/Plan.mkd", in: root)
        try writeUTF8("---\naliases: Shared\n---\n", to: "Z/Plan.md", in: root)
        try writeUTF8("---\naliases: Map\n---\n[[Map]]", to: "Hidden/Private.md", in: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Alias.md"),
                                                   withDestinationURL: root.appendingPathComponent("Hidden/Private.md"))
        let source = #"""
        ---
        title: "[[Map]]"
        ---
        [[Plan]] [[Shared]] ![[Cover.png]] [[#Local]]
        [[map#Trip|Read]] [[map#Trip|Read]] ![[./Plan#Next]] [[Plan.mkd]]
        [[/Notes/Plan]] [[../Notes/Plan.mkd]] [same](Plan) <a href="Plan.mkd">open</a>
        \[[Map]] `[[Map]]` <!-- [[Map]] --> [label [[Map]]](missing.md)
        `multiline
        [[Map]] [skip](Plan)`

        <!-- [[Map]] -->

            [[Map]]

        > ```
        > [[Map]] [skip](Plan)
        > ```

        [[../../Notes/Plan]] [escape](../../Notes/Plan) [remote](//Notes/Plan.mkd)
        """#
        try writeUTF8(source, to: "Notes/A.md", in: root)
        let result = try MCPReadService.backlinks(library: library, path: "Notes/Plan.mkd")
        XCTAssertFalse(result.incomplete)
        XCTAssertEqual(result.backlinks.map(\.path), ["Notes/A.md"])
        let entry = try XCTUnwrap(result.backlinks.first)
        XCTAssertEqual(entry.revision, DocumentRevisionHasher.sha256Hex(data: Data(source.utf8)))
        XCTAssertEqual(entry.references.map(\.rawHref), ["[[map#Trip|Read]]", "[[map#Trip|Read]]", "![[./Plan#Next]]",
                                                         "[[Plan.mkd]]", "[[/Notes/Plan]]", "[[../Notes/Plan.mkd]]", "Plan", "Plan.mkd"])
        XCTAssertEqual(entry.references.map(\.line), [5, 5, 5, 5, 6, 6, 6, 6])
        XCTAssertEqual(entry.references.compactMap(\.fragment), ["Trip", "Trip", "Next"])
        XCTAssertTrue(try MCPReadService.backlinks(library: library, path: "Z/Plan.md").backlinks.isEmpty)
    }

    func testExtensionlessBacklinksIncludeAllFormatsAndRejectAmbiguity() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        for ext in DocumentFormat.markdownExtensions {
            let path = "Guide." + ext
            let url = try writeUTF8("# Guide", to: path, in: root)
            try writeUTF8("[one](Guide) [two][ref]\n\n[ref]: Guide#top", to: "Index.md", in: root)
            let result = try MCPReadService.backlinks(library: library, path: path)
            XCTAssertEqual(result.backlinks.first?.references.map(\.rawHref), ["Guide", "Guide#top"])
            try FileManager.default.removeItem(at: url)
        }
        try writeUTF8("# Guide", to: "Guide.md", in: root)
        try writeUTF8("# Guide", to: "Guide.mdown", in: root)
        try writeUTF8("[one](Guide) [[Guide]] [[Guide.md]]", to: "Index.md", in: root)
        XCTAssertTrue(try MCPReadService.backlinks(library: library, path: "Guide.mdown").backlinks.isEmpty)
        XCTAssertEqual(try MCPReadService.backlinks(library: library, path: "Guide.md").backlinks.first?.references.map(\.rawHref), ["[[Guide.md]]"])
    }

    func testHTMLCommentsAndLinksInInterruptedParagraphs() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("# Plan", to: "Plan.md", in: root)
        try writeUTF8("# Meeting", to: "Meeting 10:30.md", in: root)
        try writeUTF8("""
        [meeting](Meeting%2010%3A30.md)

          <!-- [[Plan]] -->

          <p><a href="Plan.md">Block</a></p>

        Continued
          <a href="Plan.md">Inline</a>
          <!-- [[Plan]] -->

        [one](Plan.md)
        See [two](Plan.md) <a href="Plan.md">three</a> [[Plan]]
        | [four](Plan.md) | [[Plan]] |
        | --- | --- |
        """, to: "Index.md", in: root)
        let result = try MCPReadService.backlinks(library: library, path: "Plan.md")
        XCTAssertEqual(result.backlinks.first?.references.map(\.line), [5, 8, 11, 12, 12, 12, 13, 13])
        XCTAssertEqual(try MCPReadService.backlinks(library: library, path: "Meeting 10:30.md").backlinks.first?.references.map(\.line), [1])
    }

    func testMixedCaseCandidatesAndLongUnicodeReferences() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("# Guide", to: "Guide.MD", in: root)
        try writeUTF8("# Guide", to: "Guide.mkd", in: root)
        let heading = String(repeating: "🪐", count: 200)
        try writeUTF8("[short](Guide) [[Guide.mkd#\(heading)]]", to: "Index.md", in: root)
        let result = try MCPReadService.backlinks(library: library, path: "Guide.mkd")
        let entry = try XCTUnwrap(result.backlinks.first)
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("Guide.md").path) {
            XCTAssertEqual(entry.references.count, 1)
        } else {
            // `Guide.MD` is a different name here, so the short link has only one match.
            XCTAssertEqual(entry.references.count, 2)
            XCTAssertEqual(entry.references.first?.rawHref, "Guide")
        }
        XCTAssertTrue(result.incomplete)
        XCTAssertFalse(result.truncated)
        XCTAssertTrue(entry.referencesTruncated)
        let reference = try XCTUnwrap(entry.references.last)
        for value in [reference.context, reference.rawHref, try XCTUnwrap(reference.fragment)] {
            XCTAssertLessThanOrEqual(value.utf8.count, 512)
            XCTAssertFalse(value.contains("�"))
        }
    }

    func testBacklinksBoundDetailsAndReportUnavailableSources() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("# Plan", to: "Plan.md", in: root)
        try writeUTF8("[[Plan]] [local](Plan.md)", to: "Index.md", in: root)
        try writeUTF8("[[/Plan]]", to: "Cloud/Plan.md", in: root)
        try writeUTF8(#"<a href="Plan.md">Plan</a>"#, to: "Offline.html", in: root)
        let available = try MCPReadService.backlinks(library: library, path: "Plan.md")
        XCTAssertFalse(available.incomplete)
        XCTAssertEqual(Set(available.backlinks.map(\.path)), ["Cloud/Plan.md", "Index.md", "Offline.html"])
        let htmlOffline = ICloudDrive { url in
            ICloudMetadata(isUbiquitous: false, availability: url.lastPathComponent == "Offline.html" ? .unavailable : .local)
        }
        let withoutHTML = try ICloudDrive.$current.withValue(htmlOffline) {
            try MCPReadService.backlinks(library: library, path: "Plan.md")
        }
        XCTAssertTrue(withoutHTML.incomplete)
        XCTAssertEqual(Set(withoutHTML.backlinks.map(\.path)), ["Cloud/Plan.md", "Index.md"])

        let drive = ICloudDrive { url in
            switch url.lastPathComponent {
            case "Offline.html": ICloudMetadata(isUbiquitous: false, availability: .unavailable)
            case "Plan.md" where url.deletingLastPathComponent().lastPathComponent == "Cloud":
                ICloudMetadata(isUbiquitous: true, availability: .cloudOnly)
            default: ICloudMetadata(isUbiquitous: false, availability: .local)
            }
        }
        let partial = try ICloudDrive.$current.withValue(drive) {
            try MCPReadService.backlinks(library: library, path: "Plan.md")
        }
        XCTAssertTrue(partial.incomplete)
        XCTAssertFalse(partial.truncated)
        XCTAssertEqual(partial.backlinks.map(\.path), ["Index.md"])
        XCTAssertEqual(partial.backlinks.first?.references.map(\.rawHref), ["Plan.md"])
        try writeUTF8(String(repeating: "[[/Plan]] ", count: 40), to: "A.md", in: root)
        let limited = try MCPReadService.backlinks(library: library, path: "Plan.md", limit: 1)
        XCTAssertTrue(limited.incomplete)
        XCTAssertTrue(limited.truncated)
        XCTAssertEqual(limited.backlinks.first?.references.count, 16)
        XCTAssertEqual(limited.backlinks.first?.referencesTruncated, true)
    }

    func testLongLineUnicodeSnippetAndPercentEncodedUnicodeBacklinks() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("UnicodeLib", isDirectory: true)

        let longPrefix = String(repeating: "İstanbul ß café ", count: 25)
        let longBody = "# Unicode Search\n\n\(longPrefix)TargetPhraseHere \(longPrefix)\n"
        try writeUTF8(longBody, to: "long.md", in: root)

        let targetRel = "docs/my note 日本語.md"
        try writeUTF8("# 日本語ノート\nBody.\n", to: targetRel, in: root)
        try writeUTF8(
            """
            # Links
            Percent: [P](docs/my%20note%20%E6%97%A5%E6%9C%AC%E8%AA%9E.md#top)
            Angle: [A](<docs/my note 日本語.md>)
            """,
            to: "links.md",
            in: root
        )

        let library = LibraryRecord(displayName: "UnicodeLib", rootPath: root.path)

        // Long-line diacritic/Unicode snippet must never crash and must stay bounded
        let hits = try MCPReadService.search(query: "cafe targetphrasehere", in: [library])
        XCTAssertEqual(hits.hits.count, 1)
        let snippet = try XCTUnwrap(hits.hits.first?.snippet)
        XCTAssertLessThanOrEqual(snippet.count, 190)
        XCTAssertTrue(snippet.contains("café TargetPhraseHere"), snippet)

        // Percent-encoded and angle-bracketed Unicode links resolve to the target
        let backlinks = try MCPReadService.backlinks(library: library, path: targetRel)
        XCTAssertEqual(backlinks.backlinks.map(\.path), ["links.md"])
        XCTAssertEqual(backlinks.backlinks.first?.references.count, 2)
        XCTAssertEqual(backlinks.backlinks.first?.references.first?.fragment, "top")
    }

    func testContractSignaturesAndExpectedRevisionEnforcement() throws {
        // Compile-time check for convergence signatures shared with Server, Write, and Review teams.
        let readFn: @Sendable (LibraryRecord, String) throws -> Data = MCPReadService.read(library:path:)
        let resolveSectionFn: @Sendable (Data, String) throws -> Range<Int> = MCPReadService.sectionRange(in:sectionID:)

        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let content = "# Contract\n\n## Details\nBody.\n"
        try writeUTF8(content, to: "contract.md", in: workspace)
        let library = LibraryRecord(displayName: "Contract", rootPath: workspace.path)

        let rawData = try readFn(library, "contract.md")
        let rev = DocumentRevisionHasher.sha256Hex(data: rawData)
        let wrongRev = String(repeating: "0", count: 64)

        let outline = try MCPReadService.outline(library: library, path: "contract.md", expectedRevision: rev)
        let range = try resolveSectionFn(rawData, outline.sections[1].sectionID)
        XCTAssertEqual(String(decoding: rawData[range], as: UTF8.self), "## Details\nBody.\n")

        // Mismatched expectedRevision fails on readDocument and outline
        XCTAssertThrowsError(
            try MCPReadService.readDocument(library: library, path: "contract.md", expectedRevision: wrongRev)
        ) { error in
            XCTAssertEqual(error as? MCPReadError, .staleRevision(expectedRevision: wrongRev, actualRevision: rev))
        }
        XCTAssertThrowsError(
            try MCPReadService.outline(library: library, path: "contract.md", expectedRevision: wrongRev)
        ) { error in
            XCTAssertEqual(error as? MCPReadError, .staleRevision(expectedRevision: wrongRev, actualRevision: rev))
        }
    }

    // MARK: - Snake-Case Wire JSON Serialization

    func testAllPublicResultsEncodeWithSnakeCaseWireKeysAndRoundTrip() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Wire", isDirectory: true)
        try writeUTF8("# Plan\n\n## Rollback\nCheck [Ref](ref.md#step-1).\n", to: "plan.md", in: root)
        try writeUTF8("# Ref\n\n## Step 1\nDetails.\n", to: "ref.md", in: root)

        let library = LibraryRecord(displayName: "Wire", rootPath: root.path)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        // 1. Document List
        let list = try MCPReadService.listDocuments(in: library)
        let listJSON = try jsonObject(from: encoder.encode(list))
        XCTAssertNotNil(listJSON["total_count"])
        XCTAssertNotNil(listJSON["has_more"])
        let firstDoc = try XCTUnwrap((listJSON["documents"] as? [[String: Any]])?.first)
        XCTAssertNotNil(firstDoc["library_id"])
        XCTAssertNotNil(firstDoc["byte_count"])
        XCTAssertEqual(try decoder.decode(MCPDocumentListResult.self, from: encoder.encode(list)), list)

        // 2. Document Read
        let readDoc = try MCPReadService.readDocument(library: library, path: "plan.md")
        let readJSON = try jsonObject(from: encoder.encode(readDoc))
        XCTAssertNotNil(readJSON["library_id"])
        XCTAssertNotNil(readJSON["byte_count"])
        XCTAssertEqual(readJSON["revision"] as? String, readDoc.revision)
        XCTAssertEqual(try decoder.decode(MCPDocumentReadResult.self, from: encoder.encode(readDoc)), readDoc)

        // 3. Outline
        let outline = try MCPReadService.outline(library: library, path: "plan.md")
        let outlineJSON = try jsonObject(from: encoder.encode(outline))
        XCTAssertNotNil(outlineJSON["library_id"])
        let firstSection = try XCTUnwrap((outlineJSON["sections"] as? [[String: Any]])?.first)
        XCTAssertNotNil(firstSection["section_id"])
        XCTAssertNotNil(firstSection["heading_path"])
        XCTAssertNotNil(firstSection["occurrence_index"])
        XCTAssertNotNil(firstSection["end_line"])
        XCTAssertNotNil(firstSection["byte_start"])
        XCTAssertNotNil(firstSection["byte_end"])
        XCTAssertEqual(try decoder.decode(MCPOutlineResult.self, from: encoder.encode(outline)), outline)

        // 4. Section Read
        let sec = try MCPReadService.readSection(
            library: library,
            path: "plan.md",
            sectionID: outline.sections[1].sectionID
        )
        let secJSON = try jsonObject(from: encoder.encode(sec))
        XCTAssertNotNil(secJSON["library_id"])
        XCTAssertEqual(try decoder.decode(MCPSectionReadResult.self, from: encoder.encode(sec)), sec)

        // 5. Search
        let search = try MCPReadService.search(query: "Rollback", in: [library])
        let searchJSON = try jsonObject(from: encoder.encode(search))
        XCTAssertNotNil(searchJSON["total_matches"])
        let firstHit = try XCTUnwrap((searchJSON["hits"] as? [[String: Any]])?.first)
        XCTAssertNotNil(firstHit["library_id"])
        XCTAssertNotNil(firstHit["matched_heading"])
        XCTAssertNotNil(firstHit["section_id"])
        XCTAssertEqual(try decoder.decode(MCPSearchResult.self, from: encoder.encode(search)), search)

        // 6. Backlinks
        let backlinks = try MCPReadService.backlinks(library: library, path: "ref.md")
        let backlinksJSON = try jsonObject(from: encoder.encode(backlinks))
        XCTAssertNotNil(backlinksJSON["library_id"])
        XCTAssertNotNil(backlinksJSON["total_count"])
        let firstBacklink = try XCTUnwrap((backlinksJSON["backlinks"] as? [[String: Any]])?.first)
        let firstRef = try XCTUnwrap((firstBacklink["references"] as? [[String: Any]])?.first)
        XCTAssertNotNil(firstRef["raw_href"])
        XCTAssertEqual(try decoder.decode(MCPBacklinksResult.self, from: encoder.encode(backlinks)), backlinks)
    }

    private func jsonObject(from data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
