@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class TagRenameTests: XCTestCase {
    typealias Fixture = LinkImpactTests.Fixture
    let rename = TagRename(from: "travel", to: "trips")!

    private func check(_ input: String, _ expected: String, from: String = "travel", to: String = "trips") throws {
        let operation = try XCTUnwrap(TagRename(from: from, to: to))
        let result = try operation.rewrite(input, metadata: .extract(from: input))
        XCTAssertEqual(result?.data ?? Data(input.utf8), Data(expected.utf8), input)
    }

    func testYAMLAndMixedEndings() throws {
        for (input, expected) in [
            ("travel", "trips"), ("'travel'", "'trips'"), ("\" #Travel/日本 \"", "\" #trips/日本 \""),
            ("[海, 'travel', \"#Travel/日本\"]", "[海, 'trips', \"#trips/日本\"]"),
            ("[travel, trips]", "[trips]"), ("[trips, travel]", "[trips]"),
            ("\r\n  - Travel # summer\n  - trips", "\r\n  - trips # summer\n  - trips"),
            ("\r\n  - travel\r\n  - trips", "\r\n  - trips")
        ] {
            let start = "\u{feff}---\r\naliases: [travel]\ntitle: travel\rTags: "
            let end = "  # travel\r\n---\r\n"
            try check(start + input + end + "#Travel/Day\r#travel\n", start + expected + end + "#trips/Day\r#trips\n")
        }
    }

    func testProseOnly() throws {
        let untouched = """
        `#travel` [#travel](#travel) ![#travel](image) [[#travel]] <!-- #travel -->
        https://example.com/#travel \\#travel &#35;travel #traveler x#travel

        ```
        #travel
        ```

        """
        try check(untouched + "#travel #Travel", untouched + "#trips #trips")
        try check("> #travel\nlazy #travel `#travel`", "> #trips\nlazy #trips `#travel`")
        try check("| a | b |\n|---|---|\n| x\\|y #travel | `#travel` |", "| a | b |\n|---|---|\n| x\\|y #trips | `#travel` |")
    }

    func testNormalizationCaseAndBranches() throws {
        try check("#travel #TRAVEL #Travel", "#Travel #Travel #Travel", to: "Travel")
        try check("#cafe\u{301}/海 #CAFÉ", "#trips/海 #trips", from: "café")
        try check("#travel #travel/x", "#travel/old #travel/old/x", to: "travel/old")
        try check("#travel/old #travel/old/x", "#travel/old #travel/old/x", to: "travel/old")
        try check("#2026/travel", "#trips/travel", from: "2026")
        try check("#travel/old/x #travel", "#travel/x #travel", from: "travel/old", to: "travel")
        try check("#trips #trips/x", "#trips #trips/x")
        XCTAssertNil(TagRename(from: "travel", to: "a//b"))
    }

    func testUnsafeHeadersAndAmbiguousSource() {
        for input in ["tags: &a travel\naliases: *a", "tags: [", "tags: \"tra\\u0076el\"", String(repeating: "x", count: 65537)] {
            let source = "---\n\(input)\n---\n#travel"
            XCTAssertThrowsError(try rename.rewrite(source, metadata: .extract(from: source)))
        }
        let entity = "#tra&#118;el #travel"
        XCTAssertThrowsError(try rename.rewrite(entity, metadata: .extract(from: entity)))
    }

    func testUntouchedBytes() throws {
        for i in 0..<80 {
            let newline = ["\n", "\r", "\r\n"][i % 3]
            let prefix = String(repeating: "🦊 e\u{301} `#travel`  ", count: i) + newline
            let suffix = newline + "<!-- #travel -->" + newline + String(repeating: " ", count: i)
            try check(prefix + "Go #Travel/日本" + suffix, prefix + "Go #trips/日本" + suffix)
        }
    }

    func testQueries() throws {
        for (input, expected, conflicts) in [
            ("  TAG:#Travel/日本\t-tag:travel  has:task", "  TAG:#trips/日本\t-tag:trips  has:task", Set<String>()),
            ("\"text tag:travel\" tag:travel", "\"text tag:travel\" tag:trips", []),
            ("tag:trips tag:travel  -tag:travel", "tag:trips   -tag:trips", ["trips"]),
            ("tag:travel -tag:TRIPS", "tag:trips -tag:TRIPS", ["trips"]),
            ("tag:other tag:other \" tag:travel", "tag:other tag:other \" tag:travel", [])
        ] {
            let output = try rename.rewriteQuery(input)
            XCTAssertEqual(Data(output.query.utf8), Data(expected.utf8))
            XCTAssertEqual(output.contradictions, conflicts)
        }
    }

    func testStalenessAndPartialFailure() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for path in ["A.md", "B.md", "C.md"] { try f.write(path, "#travel #travel/x #trips") }
        let preview = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        XCTAssertTrue(preview.merge)
        XCTAssertEqual(preview.rows.map(\.count), [2, 2, 2])
        try f.write("B.md", "#travel edited")
        XCTAssertThrowsError(try preview.apply(stateURL: f.state, openNote: nil))
        XCTAssertEqual(try f.read("A.md"), "#travel #travel/x #trips")
        let fresh = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        let result = try fresh.apply(stateURL: f.state, openNote: "A.md") { path in
            if path == "B.md" { try f.write(path, "Someone else’s work") }
        }
        XCTAssertEqual(result.remaining, ["B.md"])
        XCTAssertEqual(result.failureReasons["B.md"], "Changed on disk")
        XCTAssertEqual(result.openNote?.data, Data("#trips #trips/x #trips".utf8))
        XCTAssertEqual(try f.read("B.md"), "Someone else’s work")
        XCTAssertEqual(try f.read("C.md"), "#trips #trips/x #trips")
        XCTAssertTrue(try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state).rows.isEmpty)
    }

    func testExclusionsDraftsAndCloud() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var library = f.library
        library.exclusions = ["East"]
        for path in ["East/Brief.md", "Lock.md", "Draft.md", "Cloud.md", "Page.html", ".Sky.md.icloud"] { try f.write(path, "#travel") }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.file("Lock.md").path)
        try FileManager.default.createSymbolicLink(at: f.file("Shortcut.md"), withDestinationURL: f.file("East/Brief.md"))
        try Data([0xff]).write(to: f.file("Invalid.md"))
        try Data(repeating: 65, count: 2_097_153).write(to: f.file("Huge.md"))
        let id = DocumentID(libraryID: library.id, relativePath: "Draft.md")
        _ = try await EditorDraftStore(stateURL: f.state).save(EditorDraft(documentID: id, baseRawData: Data("#travel".utf8), editedText: "draft"))
        let cloud = ICloudDrive(metadata: { url in
            let remote = ["Cloud.md", ".Sky.md.icloud"].contains(url.lastPathComponent)
            return ICloudMetadata(isUbiquitous: remote, availability: remote ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Unexpected download") })
        let plan = try ICloudDrive.$current.withValue(cloud) {
            try TagRenamePreview(library: library, rename: rename, stateURL: f.state)
        }
        XCTAssertTrue(plan.rows.isEmpty)
        for path in ["East", "Draft.md", "Lock.md", "Cloud.md", "Sky.md", "Invalid.md", "Huge.md"] { XCTAssertNotNil(plan.skipped[path], path) }
        XCTAssertNil(plan.skipped["Page.html"])
    }

    func testOpenEditorAndCancellation() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Note.md", "#travel")
        let store = AppStore(persistence: PersistenceStore(fileURL: f.state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: f.library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        let id = DocumentID(libraryID: f.library.id, relativePath: "Note.md")
        store.openDocument(id)
        await store.loadTask?.value
        store.sourceEditor.beginEditing()
        for _ in 0..<200 where !store.sourceEditor.isEditing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.sourceEditor.isEditing)
        let preview = try await store.previewTagRename(rename, in: f.library)
        let saved = try await store.applyTagRename(preview)
        XCTAssertTrue(saved.remaining.isEmpty)
        XCTAssertEqual(store.sourceEditor.text, "#trips")
        XCTAssertFalse(store.sourceEditor.session.hasActiveConflict)
        let reverse = try await store.previewTagRename(XCTUnwrap(TagRename(from: "trips", to: "travel")), in: f.library)
        XCTAssertEqual(reverse.rows.map(\.id), ["Note.md"])
        store.sourceEditor.text = "Keep this"
        do {
            _ = try await store.applyTagRename(reverse)
            XCTFail("Unsaved text should block the write")
        } catch {}
        XCTAssertEqual(store.sourceEditor.text, "Keep this")
        let blocked = try await store.previewTagRename(reverse.rename, in: f.library)
        XCTAssertNotNil(blocked.skipped["Note.md"])
        let task = Task { try await store.previewTagRename(rename, in: f.library) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch {}
    }
}
