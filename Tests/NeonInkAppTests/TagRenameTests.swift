@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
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
        for input in ["tags: &a travel\naliases: *a", "tags: [", "tags: \"tra\\u0076el\"", "tags: travel\n" + String(repeating: "x", count: 65537)] {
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
            ("tag:travel has:task -has:attachment modified:7d film", "tag:trips has:task -has:attachment modified:7d film", []),
            ("\"text tag:travel\" tag:travel", "\"text tag:travel\" tag:trips", []),
            ("tag:trips tag:travel  -tag:travel", "tag:trips   -tag:trips", ["trips"]),
            ("tag:travel -tag:TRIPS", "tag:trips -tag:TRIPS", ["trips"]),
            ("tag:travel/japan -tag:trips", "tag:trips/japan -tag:trips", ["trips/japan"]),
            ("tag:trips/japan -tag:travel", "tag:trips/japan -tag:trips", ["trips/japan"]),
            ("tag:travel/japan -tag:travel", "tag:trips/japan -tag:trips", []),
            ("tag:a -tag:a tag:travel", "tag:a -tag:a tag:trips", []),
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
        try await settle(store, f)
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

    func testBreaksHeadersAndExcerpts() throws {
        try check("---\nJust prose", "---\nJust prose")
        try check("---\nGo #travel", "---\nGo #trips")
        try check("---\ntags: travel\nTags: [Travel/japan]\n---\n#travel", "---\ntags: trips\nTags: [trips/japan]\n---\n#trips")
        for source in ["---\nTags: [travel", "---\ninvalid: [TRAVEL\n...\nBody"] {
            XCTAssertThrowsError(try rename.rewrite(source, metadata: .extract(from: source)))
        }
        let text = String(repeating: "🌍", count: 80) + " #travel " + String(repeating: "🌏", count: 320)
        let change = try XCTUnwrap(rename.rewrite(text, metadata: .extract(from: text)))
        XCTAssertTrue(change.before.contains("#travel"))
        XCTAssertTrue(change.after.contains("#trips"))
        XCTAssertFalse((change.before + change.after).contains("\u{fffd}"))
    }

    func testCancellationAndRetryKeepOriginalDecision() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for name in ["A.md", "B.md", "C.md"] { try f.write(name, "#travel") }
        let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        XCTAssertFalse(plan.merge)
        XCTAssertThrowsError(try plan.apply(stateURL: f.state, openNote: nil) { _ in throw CancellationError() }) {
            XCTAssertTrue($0 is CancellationError)
        }
        XCTAssertEqual(try f.read("A.md"), "#travel")
        var attempts = [String]()
        let result = try plan.apply(stateURL: f.state, openNote: nil) { path in
            attempts.append(path)
            if path == "B.md" { throw CancellationError() }
        }
        XCTAssertEqual(attempts, ["A.md", "B.md"])
        XCTAssertEqual(result.remaining, ["B.md", "C.md"])
        XCTAssertEqual(Set(result.failureReasons.values), ["Cancelled before saving"])
        XCTAssertEqual(try f.read("A.md"), "#trips")
        try f.write("New.md", "#travel")
        let retry = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state, retry: plan.retry(result))
        XCTAssertFalse(retry.merge)
        XCTAssertEqual(retry.rows.map(\.id), ["B.md", "C.md"])
        XCTAssertTrue(try retry.apply(stateURL: f.state, openNote: nil).remaining.isEmpty)
        XCTAssertEqual(try f.read("New.md"), "#travel")
        XCTAssertEqual(try f.read("C.md"), "#trips")
    }

    func testRemovedRegistrationDuringApply() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for name in ["A.md", "B.md"] { try f.write(name, "#travel") }
        let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        let result = try plan.apply(stateURL: f.state, openNote: nil) { path in
            if path == "B.md" {
                try PersistenceStore(fileURL: f.state).save(AppStateSnapshot(libraries: [], selectedSidebar: .allLibraries, currentDocument: nil, appearance: .default, libraryBaselines: [:]))
            }
        }
        XCTAssertEqual(result.remaining, ["B.md"])
        XCTAssertEqual(try f.read("A.md"), "#trips")
        XCTAssertEqual(try f.read("B.md"), "#travel")
    }

    func testConflictSkippedAndApprovalClearedWithoutSubmission() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Open.md", "#travel")
        try f.write("Other.md", "#travel")
        try f.write("Retry.md", "#travel")
        let store = AppStore(persistence: PersistenceStore(fileURL: f.state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: f.library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        let open = DocumentID(libraryID: f.library.id, relativePath: "Open.md")
        let other = DocumentID(libraryID: f.library.id, relativePath: "Other.md")
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        let revisions = try XCTUnwrap(store.revisionReviewStore)
        let original = await inbox.documentState(for: other)
        let review = try XCTUnwrap(original)
        _ = try await revisions.approveByHuman(for: review, expected: DocumentRevisionAuthority(reviewState: review))
        let approved = await revisions.isRevisionApproved(for: review)
        XCTAssertTrue(approved)
        store.openDocument(open)
        await store.loadTask?.value
        store.sourceEditor.beginEditing()
        for _ in 0..<200 where !store.sourceEditor.isEditing { try await Task.sleep(for: .milliseconds(10)) }
        store.sourceEditor.text = "My edit"
        try f.write("Open.md", "#travel external")
        store.reloadCurrentDocumentPreservingAnchor(for: open)
        await store.loadTask?.value
        for _ in 0..<200 where !store.sourceEditor.session.hasActiveConflict { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(store.sourceEditor.session.hasActiveConflict)
        let first = try await store.previewTagRename(rename, in: f.library)
        var partial = LinkImpact.MoveResult()
        partial.remaining = ["Retry.md"]
        let retry = try await store.previewTagRename(rename, in: f.library, retry: first.retry(partial))
        XCTAssertNil(retry.skipped["Open.md"])
        XCTAssertEqual(retry.rows.map(\.id), ["Retry.md"])
        let retried = try await store.applyTagRename(retry)
        XCTAssertTrue(retried.remaining.isEmpty)
        XCTAssertEqual(try f.read("Retry.md"), "#trips")
        try await settle(store, f)
        let preview = try await store.previewTagRename(rename, in: f.library)
        XCTAssertNotNil(preview.skipped["Open.md"])
        XCTAssertEqual(preview.rows.map(\.id), ["Other.md"])
        _ = try await store.applyTagRename(preview)
        try await settle(store, f)
        XCTAssertEqual(store.sourceEditor.text, "My edit")
        XCTAssertTrue(store.sourceEditor.session.hasActiveConflict)
        XCTAssertEqual(try f.read("Open.md"), "#travel external")
        XCTAssertEqual(try f.read("Other.md"), "#trips")
        // The monitor posts the scan before the review store consumes it.
        for _ in 0..<300 {
            if let state = await inbox.documentState(for: other), state.currentRevision != review.currentRevision { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let updated = await inbox.documentState(for: other)
        let current = try XCTUnwrap(updated)
        XCTAssertNotEqual(review.currentRevision, current.currentRevision)
        let stillApproved = await revisions.isRevisionApproved(for: current)
        XCTAssertFalse(stillApproved)
        let submissions = await inbox.inboxCandidates()
        XCTAssertFalse(submissions.contains(where: \.isPendingInInbox))
    }

    /// Another preview waits for the scan and its results. The monitor can post
    /// a scan just before the store takes it, so look for a short quiet spell.
    private func settle(_ store: AppStore, _ f: Fixture) async throws {
        await store.lastMonitoringTask?.value
        let id = f.library.id
        var quiet = 0
        for _ in 0..<500 where quiet < 5 {
            let busy = store.pendingItemScans[id] != nil || store.applyingItemScans[id, default: 0] > 0 || !store.pendingEditorSaves.isEmpty
            quiet = busy ? 0 : quiet + 1
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(quiet, 5, "The library scan didn't finish")
    }

    private func workspace(_ f: Fixture, searches: [SavedSearch], other: LibraryRecord? = nil) async throws -> AppStore {
        let persistence = PersistenceStore(fileURL: f.state)
        var state = persistence.load()
        if let other { state.libraries.append(other) }
        state.savedSearches = searches
        try persistence.save(state)
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: f.library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        return store
    }

    func testScopedCollectionsAndAllLibraries() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let folder = f.base.appendingPathComponent("Second")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let other = LibraryRecord(displayName: "Second", rootPath: folder.path, rootIdentity: LibraryRootIdentity.capture(at: folder))
        let local = SavedSearch(name: "Trips", query: " TAG:travel/x\t-tag:trips \"tag:travel\" has:task ", scope: .library(f.library.id))
        let all = SavedSearch(name: "All", query: "tag:travel")
        let elsewhere = SavedSearch(name: "Other", query: "tag:travel", scope: .library(other.id))
        let store = try await workspace(f, searches: [local, all, elsewhere], other: other)
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertTrue(plan.rows.isEmpty)
        store.offlineLibraryIDs.insert(other.id)
        let offline = try await store.previewTagRename(rename, in: f.library)
        XCTAssertNil(offline.collections[1].change)
        XCTAssertEqual(plan.collections.map(\.id), [local.id, all.id])
        XCTAssertTrue(plan.collections[0].contradiction)
        XCTAssertNotNil(plan.collections[1].reason)
        let result = try await store.applyTagRename(plan)
        XCTAssertEqual(result.collections, .updated)
        XCTAssertEqual(store.savedSearches.map(\.query), [" TAG:trips/x\t-tag:trips \"tag:travel\" has:task ", all.query, elsewhere.query])
        XCTAssertEqual(PersistenceStore(fileURL: f.state).load().savedSearches, store.savedSearches)
    }

    func testSingleLibraryCoverageAndActiveCollection() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let all = SavedSearch(name: "All", query: "tag:travel tag:trips")
        let local = SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id))
        let store = try await workspace(f, searches: [all, local])
        defer { store.shutdownMonitoring() }
        try f.write("Broken.md", "---\ntags: [travel")
        let skipped = try await store.previewTagRename(rename, in: f.library)
        XCTAssertTrue(skipped.incompleteCoverage)
        XCTAssertNil(skipped.collections[0].change)
        XCTAssertNotNil(skipped.collections[1].change)
        try f.write("Broken.md", "Plain text")
        store.selectSidebar(.collection(all.id))
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertFalse(plan.incompleteCoverage)
        XCTAssertEqual(plan.collections[0].change?.newQuery, "tag:trips ")
        let token = store.collectionResults.token
        let result = try await store.applyTagRename(plan)
        XCTAssertEqual(result.collections, .updated)
        XCTAssertEqual(store.activeCollection?.query, "tag:trips ")
        XCTAssertGreaterThan(store.collectionResults.token, token)
    }

    func testCollectionConflictsLeaveNotesAndAllowCollectionOnlyRetry() async throws {
        for action in ["scope", "delete", "query"] {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.write("Plan.md", "#travel")
            let first = SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id))
            let second = SavedSearch(name: "Other", query: "-tag:travel", scope: .library(f.library.id))
            let store = try await workspace(f, searches: [first, second])
            defer { store.shutdownMonitoring() }
            let plan = try await store.previewTagRename(rename, in: f.library)
            if action == "delete" {
                try store.removeCollection(second.id)
            } else {
                var changed = second
                if action == "scope" { changed.scope = .allLibraries } else { changed.query = "tag:beach" }
                try store.saveCollection(changed, replacing: second)
            }
            let before = store.savedSearches
            let result = try await store.applyTagRename(plan)
            XCTAssertEqual(result.collections, .conflict)
            XCTAssertEqual(store.savedSearches, before)
            XCTAssertEqual(try f.read("Plan.md"), "#trips")
            try f.write("New.md", "#travel")
            let retry = try await store.previewTagRename(rename, in: f.library, retry: plan.retry(result.notes))
            XCTAssertTrue(retry.rows.isEmpty)
            let retried = try await store.applyTagRename(retry)
            XCTAssertEqual(retried.collections, .updated)
            XCTAssertEqual(store.savedSearches.first?.query, "tag:trips")
            XCTAssertEqual(try f.read("New.md"), "#travel")
        }
    }

    func testPartialWritesDeferCollections() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for path in ["A.md", "B.md"] { try f.write(path, "#travel") }
        let search = SavedSearch(name: "All", query: "tag:travel")
        let store = try await workspace(f, searches: [search])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        let result = try await store.applyTagRename(plan) { path in
            if path == "B.md" { throw ItemOperationError.changed }
        }
        XCTAssertEqual(result.collections, .pendingNotes)
        XCTAssertEqual(store.savedSearches, [search])
        try await settle(store, f)
        let retry = try await store.previewTagRename(rename, in: f.library, retry: plan.retry(result.notes))
        XCTAssertEqual(retry.rows.map(\.id), ["B.md"])
        let finished = try await store.applyTagRename(retry)
        XCTAssertEqual(finished.collections, .updated)
        XCTAssertEqual(store.savedSearches.first?.query, "tag:trips")
        // The index may not have read the first try's notes either.
        let saved = retry.rewritten(finished.notes)
        XCTAssertEqual(Set(saved.keys.map(\.relativePath)), ["A.md", "B.md"])
        for (id, note) in saved {
            XCTAssertEqual(note.replaced, [DocumentRevisionHasher.sha256Hex(data: Data("#travel".utf8))])
            XCTAssertEqual(note.written, try DocumentRevisionHasher.sha256Hex(data: Data(f.read(id.relativePath).utf8)))
        }
    }

    private func syncIndex(_ store: AppStore, _ f: Fixture) async throws {
        try await settle(store, f)
        await store.lastSearchSyncTask?.value
        await store.collectionResults.task?.value
    }

    /// Follow every published list from the rename through the index sync. A row
    /// that vanishes for one update is enough to move the keyboard selection.
    private func recordRows(_ store: AppStore) -> (rows: () -> [[String]], stop: () -> Void) {
        final class Log { var rows = [[String]]() }
        let log = Log()
        let task = Task { @MainActor in
            for await rows in Observations({ store.visibleDocuments.map(\.relativePath) }) { log.rows.append(rows) }
        }
        return ({ log.rows }, { task.cancel() })
    }

    func testMergeKeepsOpenRowsThroughIndexSync() async throws {
        for status in [ReadingFilter.Status.unread, .any] {
            for matchedBefore in [false, true] {
                let f = try Fixture()
                defer { f.cleanup() }
                try f.write("A.md", "#trip\n\n- [ ] Pack")
                try f.write("B.md", (matchedBefore ? "#trip " : "") + "#travel\n\n- [ ] Book")
                let search = SavedSearch(name: "Trip", query: "tag:trip has:task", scope: .library(f.library.id), reading: .init(status: status))
                let store = try await workspace(f, searches: [search])
                defer { store.shutdownMonitoring() }
                try await syncIndex(store, f)
                store.selectSidebar(.collection(search.id))
                await store.collectionResults.task?.value
                let before = matchedBefore ? ["A.md", "B.md"] : ["A.md"]
                XCTAssertEqual(store.visibleDocuments.map(\.relativePath), before)
                let open = DocumentID(libraryID: f.library.id, relativePath: "A.md")
                store.openDocument(open)
                await flushDocumentWork(store)
                store.documentsCursor = open
                XCTAssertTrue(store.inbox.readDocuments.contains(open))
                XCTAssertEqual(store.visibleDocuments.map(\.relativePath), before)

                let merge = try XCTUnwrap(TagRename(from: "trip", to: "travel"))
                let plan = try await store.previewTagRename(merge, in: f.library)
                XCTAssertTrue(plan.merge)
                let log = recordRows(store)
                defer { log.stop() }
                for _ in 0..<200 where log.rows().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertEqual(log.rows().first, before)
                let result = try await store.applyTagRename(plan)
                XCTAssertEqual(result.collections, .updated)
                XCTAssertEqual(store.activeCollection?.query, "tag:travel has:task")
                // Nothing has read the new tag yet, so neither add B nor drop A.
                XCTAssertEqual(store.visibleDocuments.map(\.relativePath), before)
                for _ in 0..<500 where !store.collectionResults.rewritten.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
                try await syncIndex(store, f)
                XCTAssertTrue(store.collectionResults.rewritten.isEmpty)
                XCTAssertEqual(store.visibleDocuments.map(\.relativePath), ["A.md", "B.md"])
                XCTAssertTrue(log.rows().allSatisfy { $0.contains("A.md") }, "\(log.rows())")
                XCTAssertEqual(store.currentDocumentID, open)
                XCTAssertEqual(DocumentListView.selection(in: store.visibleDocuments, preferred: store.documentsCursor), open)

                // A person changing the filter still starts over.
                let current = try XCTUnwrap(store.activeCollection)
                var edited = current
                edited.query = "tag:travel"
                try store.saveCollection(edited, replacing: current)
                XCTAssertTrue(store.visibleDocuments.isEmpty)
                XCTAssertNil(store.collectionResults.retained)
                await store.collectionResults.task?.value
                XCTAssertEqual(store.visibleDocuments.map(\.relativePath), status == .any ? ["A.md", "B.md"] : ["B.md"])
            }
        }
    }

    func testStaleIndexCannotAnswerForRenamedTag() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("A.md", "#travel")
        try f.write("B.md", "#trips")
        let search = SavedSearch(name: "Trips", query: "tag:travel -tag:trips", scope: .library(f.library.id))
        let other = SavedSearch(name: "Other", query: "tag:trips", scope: .library(f.library.id))
        let store = try await workspace(f, searches: [search, other])
        defer { store.shutdownMonitoring() }
        try await syncIndex(store, f)
        let results = store.collectionResults
        let id = DocumentID(libraryID: f.library.id, relativePath: "A.md")
        let indexed = await store.searchCoordinator.currentIndex()
        let index = try XCTUnwrap(indexed)
        let revision = try await index.indexedRevision(libraryID: id.libraryID, relativePath: id.relativePath)
        let old = try XCTUnwrap(revision)
        func rows() -> [String] { store.visibleDocuments.map(\.relativePath) }
        func select(_ search: SavedSearch) async {
            store.selectSidebar(.collection(search.id))
            await results.task?.value
        }
        // The index never leaves the old revision, as after an undone rename.
        func startWaiting(refreshing: Bool = true) async throws {
            await select(search)
            XCTAssertEqual(rows(), ["A.md"])
            try store.updateSavedSearchQueries([.init(id: search.id, expectedQuery: search.query, newQuery: "tag:trips")],
                                               replacing: [id: .init(replaced: [old], written: "new")])
            await results.task?.value
            XCTAssertEqual(rows(), ["A.md"])
            if refreshing {
                store.refreshCollection()
                await results.task?.value
                XCTAssertEqual(rows(), ["A.md"])
            }
            XCTAssertEqual(results.rewritten, [id: [old]])
        }
        func restoreQuery() throws {
            var original = try XCTUnwrap(store.savedSearches.first { $0.id == search.id })
            let changed = original
            original.query = search.query
            try store.saveCollection(original, replacing: changed)
        }

        // Large renames, disconnected libraries and cancelled requests.
        var many = Dictionary(uniqueKeysWithValues: (0..<2000).map { (DocumentID(libraryID: id.libraryID, relativePath: "\($0).md"), Set([old])) })
        let coordinator = store.searchCoordinator
        let passed = try await coordinator.collectionMatches("tag:trips", in: [f.library], replacing: many)
        XCTAssertEqual(passed?.map(\.relativePath), ["B.md"])
        many[id] = ["newer", old]
        let held = try await coordinator.collectionMatches("tag:trips", in: [f.library], replacing: many)
        XCTAssertNil(held)
        let removed = [DocumentID(libraryID: UUID(), relativePath: "A.md"): Set([old])]
        let connected = try await coordinator.collectionMatches("tag:trips", in: [f.library], replacing: removed)
        XCTAssertEqual(connected?.map(\.relativePath), ["B.md"])
        for notes in [many, [id: [old]]] {
            let cancelled = Task { [library = f.library] in
                withUnsafeCurrentTask { $0?.cancel() }
                return try await coordinator.collectionMatches("tag:trips", in: [library], replacing: notes)
            }
            do { _ = try await cancelled.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        }

        // Moving on ends the wait. A second refresh can't leave the new list loading.
        try await startWaiting()
        store.selectSidebar(.collection(other.id))
        XCTAssertTrue(results.rewritten.isEmpty)
        store.refreshCollection()
        await results.task?.value
        XCTAssertEqual(results.phase, .ready)
        XCTAssertEqual(rows(), ["B.md"])

        // So does editing the filter.
        try restoreQuery()
        try await startWaiting()
        try restoreQuery()
        XCTAssertTrue(results.rewritten.isEmpty)
        XCTAssertTrue(rows().isEmpty)
        await results.task?.value
        XCTAssertEqual(rows(), ["A.md"])

        // A second rename before the index catches up still waits for the first.
        try await startWaiting()
        try store.updateSavedSearchQueries([.init(id: search.id, expectedQuery: "tag:trips", newQuery: "tag:trips -tag:sea")], replacing: [id: .init(replaced: ["new"], written: "newer")])
        await results.task?.value
        XCTAssertEqual(rows(), ["A.md"])
        XCTAssertEqual(results.rewritten, [id: [old, "new"]])

        // Renaming back restores the indexed version, so there's nothing to wait for.
        try store.updateSavedSearchQueries([.init(id: search.id, expectedQuery: "tag:trips -tag:sea", newQuery: "tag:trips")],
                                           replacing: [id: .init(replaced: ["newer"], written: old)])
        XCTAssertEqual(results.rewritten, [id: ["new", "newer"]])
        await results.task?.value
        XCTAssertTrue(results.rewritten.isEmpty)
        XCTAssertEqual(rows(), ["B.md"])

        // A failed search ends the wait too.
        try restoreQuery()
        try await startWaiting(refreshing: false)
        results.refresh(reset: false, search: search, rebuilding: false) { _ in throw CocoaError(.fileReadUnknown) }
        await results.task?.value
        XCTAssertEqual(results.phase, .failed)
        XCTAssertTrue(results.rewritten.isEmpty)
        try restoreQuery()
        await results.task?.value

        // Otherwise the current index answers shortly after the scan.
        results.rewriteGrace = .seconds(2)
        try await startWaiting(refreshing: false)
        for _ in 0..<500 where !results.rewritten.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        await results.task?.value
        XCTAssertTrue(results.rewritten.isEmpty)
        XCTAssertEqual(results.phase, .ready)
        XCTAssertEqual(rows(), ["B.md"])

        try restoreQuery()
        try await startWaiting(refreshing: false)
        store.shutdownMonitoring()
        XCTAssertTrue(results.rewritten.isEmpty)
    }

    func testCollectionPersistenceFailure() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let search = SavedSearch(name: "All", query: "tag:travel")
        let store = try await workspace(f, searches: [search])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        try FileManager.default.removeItem(at: f.state)
        try FileManager.default.createDirectory(at: f.state, withIntermediateDirectories: false)
        let result = try await store.applyTagRename(plan)
        XCTAssertEqual(result.collections, .saveFailed)
        XCTAssertEqual(store.savedSearches, [search])
    }

    func testUnrepresentableFilterLeavesTheRestOfTheRenameAvailable() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Plan.md", "#travel")
        let deep = "tag:travel/" + (1...15).map { "l\($0)" }.joined(separator: "/")
        let long = "tag:travel/" + String(repeating: "a", count: 245)
        let scope = FullTextSearchScope.library(f.library.id)
        let searches = [deep, long, "tag:travel"].map { SavedSearch(name: $0, query: $0, scope: scope) }
        let store = try await workspace(f, searches: searches)
        defer { store.shutdownMonitoring() }
        let nested = try XCTUnwrap(TagRename(from: "travel", to: "trips/summer"))
        let plan = try await store.previewTagRename(nested, in: f.library)
        XCTAssertEqual(plan.rows.map(\.id), ["Plan.md"])
        XCTAssertEqual(plan.collections.map { $0.change == nil }, [true, true, false])
        XCTAssertNotNil(plan.collections[0].reason)
        let result = try await store.applyTagRename(plan)
        XCTAssertEqual(result.collections, .updated)
        XCTAssertEqual(store.savedSearches.map(\.query), [deep, long, "tag:trips/summer"])
    }

    func testCollectionOnlyChangesRejectNewLibrariesFilesAndEdits() async throws {
        for action in ["library", "file", "edit"] {
            let f = try Fixture()
            defer { f.cleanup() }
            try f.write("Open.md", "Plain text")
            let search = SavedSearch(name: "All", query: "tag:travel")
            let store = try await workspace(f, searches: [search])
            defer { store.shutdownMonitoring() }
            store.openDocument(DocumentID(libraryID: f.library.id, relativePath: "Open.md"))
            await store.loadTask?.value
            store.sourceEditor.beginEditing()
            for _ in 0..<200 where !store.sourceEditor.isEditing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(store.sourceEditor.isEditing)
            let plan = try await store.previewTagRename(rename, in: f.library)
            XCTAssertNotNil(plan.collections.first?.change)
            switch action {
            case "library":
                store.libraries.append(LibraryRecord(displayName: "Second", rootPath: f.base.appendingPathComponent("Second").path))
            case "file":
                try f.write("New.md", "#travel")
            default:
                store.sourceEditor.text = "#travel"
            }
            do {
                let result = try await store.applyTagRename(plan)
                XCTAssertEqual(result.collections, .conflict, action)
                XCTAssertNotEqual(action, "file")
            } catch {
                XCTAssertEqual(action, "file", "\(error)")
            }
            XCTAssertEqual(store.savedSearches, [search], action)
            XCTAssertFalse(store.organizingItem)
        }
    }

    func testCollectionOnlyChangeBlocksOtherFileOperations() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let search = SavedSearch(name: "All", query: "tag:travel")
        let store = try await workspace(f, searches: [search])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        let first = Task { try await store.applyTagRename(plan) }
        // The main actor runs the first call up to its disk check.
        await Task.yield()
        XCTAssertTrue(store.organizingItem)
        do {
            _ = try await store.applyTagRename(plan)
            XCTFail("A second change started")
        } catch {}
        let result = try await first.value
        XCTAssertEqual(result.collections, .updated)
        XCTAssertFalse(store.organizingItem)
    }

    func testDeletedRemainingNoteKeepsCollectionsUnchanged() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for path in ["A.md", "B.md"] { try f.write(path, "#travel") }
        let search = SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id))
        let store = try await workspace(f, searches: [search])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        let partial = try await store.applyTagRename(plan) { path in
            if path == "B.md" { throw ItemOperationError.changed }
        }
        try FileManager.default.removeItem(at: f.file("B.md"))
        let retry = try await store.previewTagRename(rename, in: f.library, retry: plan.retry(partial.notes))
        XCTAssertEqual(retry.unfinished, ["B.md"])
        XCTAssertTrue(retry.rows.isEmpty)
        let result = try await store.applyTagRename(retry)
        XCTAssertEqual(result.collections, .pendingNotes)
        XCTAssertEqual(store.savedSearches, [search])
    }

    func testRenamingTheOpenNoteUpdatesAllLibraries() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Open.md", "#travel")
        let search = SavedSearch(name: "All", query: "tag:travel")
        for editing in [false, true] {
            try f.write("Open.md", "#travel")
            let store = try await workspace(f, searches: [search])
            defer { store.shutdownMonitoring() }
            store.openDocument(DocumentID(libraryID: f.library.id, relativePath: "Open.md"))
            await store.loadTask?.value
            if editing {
                store.sourceEditor.beginEditing()
                for _ in 0..<200 where !store.sourceEditor.isEditing { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertTrue(store.sourceEditor.isEditing)
            }
            let plan = try await store.previewTagRename(rename, in: f.library)
            XCTAssertNotNil(plan.collections.first?.change)
            XCTAssertFalse(plan.checked("Open.md", revision: DocumentRevisionHasher.sha256Hex(data: Data("#travel".utf8))))
            let result = try await store.applyTagRename(plan)
            XCTAssertNotNil(result.notes.openNote)
            XCTAssertEqual(result.collections, .updated, "editing: \(editing)")
            XCTAssertEqual(store.savedSearches.map(\.query), ["tag:trips"])
            XCTAssertEqual(try f.read("Open.md"), "#trips")
            try await settle(store, f)
        }
    }

    func testCollectionRetryAcceptsASaveWaitingForItsScan() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Open.md", "Plain text")
        let search = SavedSearch(name: "All", query: "tag:travel")
        let store = try await workspace(f, searches: [search])
        defer { store.shutdownMonitoring() }
        let id = DocumentID(libraryID: f.library.id, relativePath: "Open.md")
        store.openDocument(id)
        await store.loadTask?.value
        let data = Data("Plain text".utf8)
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertNotNil(plan.collections.first?.change)
        // A save after the preview has a version the preview never read.
        store.pendingEditorSaves[id] = EditorSaveReceipt(revision: DocumentRevisionHasher.sha256Hex(data: Data("#travel".utf8)), data: data)
        let newer = try await store.applyTagRename(plan)
        XCTAssertEqual(newer.collections, .conflict)
        XCTAssertEqual(store.savedSearches, [search])
        store.pendingEditorSaves[id] = EditorSaveReceipt(revision: DocumentRevisionHasher.sha256Hex(data: data), data: data)
        let result = try await store.applyTagRename(plan)
        XCTAssertEqual(result.collections, .updated)
    }
}
