import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class LinkImpactTests: XCTestCase {
    func testSingleRemainingMarkdownCandidateUsesOpenTitle() {
        let library = LibraryRecord(displayName: "Field Notes", rootPath: "/Field Notes")
        let note = DocumentID(libraryID: library.id, relativePath: "Journal/Coast.md")
        let choice = LinkChoice(source: DocumentID(libraryID: library.id, relativePath: "Index.md"),
                                revision: nil, href: "Coast.md", candidates: [note], fragment: nil, library: library)
        XCTAssertNil(choice.singleAttachment)
        XCTAssertEqual(choice.chooserTitle, "Open “Coast.md”")
    }

    struct Fixture {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let library: LibraryRecord
        var state: URL { base.appendingPathComponent("state.json") }
        func file(_ path: String) -> URL { library.rootURL.appendingPathComponent(path) }
        func read(_ path: String) throws -> String { try String(contentsOf: file(path), encoding: .utf8) }
        func plan(_ source: String = "West/Brief.md", _ destination: String = "West/Ridge.md") throws -> LibraryItemPlan {
            try LibraryItemPlan(library: library, source: source, action: .move, destination: destination)
        }

        init() throws {
            let root = base.appendingPathComponent("Northlight")
            for folder in ["West", "East", "Journal"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            library = LibraryRecord(displayName: "Northlight", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
            try PersistenceStore(fileURL: state).save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id), currentDocument: nil, appearance: .default))
            try write("West/Brief.md", "---\naliases: [Lighthouse]\n---\n# First light")
            try write("East/Brief.md", "# Harbour")
            try write("Journal/Route.md", "🌄 [The western plan](../West/Brief.md#first-light)\r\n")
            try write("Daybreak.md", "[[Brief]] and [[Lighthouse#First light|Dawn]]")
        }

        func write(_ path: String, _ text: String) throws { try Data(text.utf8).write(to: file(path)) }
        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    func testAuditRenameAndRepair() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let original = try f.read("Daybreak.md")
        let impact = try LinkImpact(plan: f.plan())
        let broken = try XCTUnwrap(impact.rows.first { $0.kind == .broken })
        XCTAssertEqual(broken.replacement, "../West/Ridge.md#first-light")
        let choice = try XCTUnwrap(impact.rows.first { $0.kind == .changed })
        XCTAssertEqual(choice.before, ["East/Brief.md", "West/Brief.md"])
        XCTAssertEqual(choice.after, ["East/Brief.md"])
        XCTAssertNil(choice.replacement)
        XCTAssertEqual(impact.rows.first { $0.kind == .unchanged }?.after, ["West/Ridge.md"])
        let result = try impact.execute([broken.id], stateURL: f.state, openNote: "Journal/Route.md")
        XCTAssertEqual(result.remaining, [])
        let saved = try XCTUnwrap(result.openNote)
        XCTAssertEqual(saved.write.path, "Journal/Route.md")
        XCTAssertNotNil(saved.write.filesystemIdentity)
        XCTAssertEqual(saved.data, try Data(contentsOf: f.file("Journal/Route.md")))
        XCTAssertEqual(try f.read("Journal/Route.md"), "🌄 [The western plan](../West/Ridge.md#first-light)\r\n")
        XCTAssertEqual(try f.read("Daybreak.md"), original)
    }

    func testBatchOrderAndPreviouslyMissingTargets() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let paths = (0...SearchDocumentBatches.maximumCount).map { "Journal/Note \($0).md" }.sorted()
        for path in paths.reversed() {
            try f.write(path, """
            ---
            summary: "[ignored](../West/Brief.md)"
            ---
            [[Lighthouse]] [Future](../West/Ridge.md) [[Ridge]]
            """)
        }
        let impact = try LinkImpact(plan: f.plan())
        XCTAssertEqual(impact.rows.map(\.id), Array(impact.rows.indices))
        let rows = impact.rows.filter { $0.source.hasPrefix("Journal/Note ") }
        XCTAssertEqual(rows.map(\.source), paths.flatMap { [$0, $0, $0] })
        XCTAssertEqual(rows.prefix(3).map(\.link), ["[[Lighthouse]]", "../West/Ridge.md", "[[Ridge]]"])
        XCTAssertTrue(rows.allSatisfy { $0.after == ["West/Ridge.md"] && $0.replacement == nil })
        XCTAssertTrue(rows.filter { $0.kind == .changed }.allSatisfy { $0.before.isEmpty })
        XCTAssertEqual(rows.filter { $0.kind == .changed }.count, paths.count * 2)
    }

    func testLockedValidationRejectsUnselectedReplacementWithIdenticalBytes() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let impact = try LinkImpact(plan: f.plan())
        let repair = try XCTUnwrap(impact.rows.first { $0.replacement != nil })
        let path = "East/Brief.md"
        try Data(contentsOf: f.file(path)).write(to: f.file(path), options: .atomic)
        try impact.preflightRepairs([repair.source])
        XCTAssertThrowsError(try impact.execute([repair.id], stateURL: f.state)) { error in
            XCTAssertEqual((error as? LinkImpact.StalePreview)?.path, path)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
        XCTAssertTrue(try f.read(repair.source).contains("../West/Brief.md"))
    }

    func testPreviewFitsOneLinkAndScrollsFourLinksOrThreeLongPaths() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Daybreak.md", "No links")
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        defer { panel.close() }

        func listHeight(count: Int, scrolls: Bool = false) throws -> CGFloat {
            let impact = try LinkImpact(plan: f.plan())
            XCTAssertEqual(impact.rows.count, count)
            let host = NSHostingView(rootView: LinkImpactList(impact: impact, rename: true, repairs: .constant([]))
                .frame(width: 516).fixedSize(horizontal: false, vertical: true))
            panel.contentView = host
            panel.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            guard scrolls else { return host.bounds.height }
            let scroll = try XCTUnwrap(subviews(of: NSScrollView.self, in: host).first, "The list can’t scroll")
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertGreaterThan(document.bounds.height, scroll.contentView.bounds.height)
            func lastPoint() -> NSRect {
                NSRect(x: 0, y: document.isFlipped ? document.bounds.maxY - 1 : document.bounds.minY, width: 1, height: 1)
            }
            XCTAssertFalse(document.visibleRect.contains(lastPoint()))
            // Rows get their real height as they appear, which can move the end.
            for _ in 0..<4 {
                document.scrollToVisible(lastPoint())
                host.layoutSubtreeIfNeeded()
            }
            XCTAssertTrue(document.visibleRect.contains(lastPoint()), "The last link stays out of reach")
            return host.bounds.height
        }

        let single = try listHeight(count: 1)
        XCTAssertGreaterThan(single, 100)
        let label = String(repeating: "Coastal observation station ", count: 7)
        for number in 1...2 {
            try f.write("Journal/\(label)\(number).md", "[Plan](../West/Brief.md)")
        }
        let wrapped = try listHeight(count: 3, scrolls: true)
        XCTAssertGreaterThan(wrapped, single)
        try f.write("Journal/Evening.md", "[Evening](../West/Brief.md)")
        // A blank first candidate would collapse the list to the summary alone.
        let longer = try listHeight(count: 4, scrolls: true)
        XCTAssertGreaterThan(longer, single)
        XCTAssertEqual(longer, wrapped, accuracy: 1)
    }

    private func makeBaselinedStore(for f: Fixture) async throws -> AppStore {
        let store = AppStore(persistence: PersistenceStore(fileURL: f.state), autoLaunchRestore: false)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: f.library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        return store
    }

    func testConfirmInvalidatesRenameAfterSourceReplacementWithoutRepairs() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let store = try await makeBaselinedStore(for: f)
        defer { store.shutdownMonitoring() }
        let source = DocumentID(libraryID: f.library.id, relativePath: "West/Brief.md")
        let model = MoveReview(store: store, library: f.library, source: source, directory: "West", rename: true)
        model.stem = "Ridge"
        model.review()
        await model.task?.value
        let preview = try XCTUnwrap(model.impact)
        XCTAssertTrue(model.repairs.isEmpty)
        try Data("Replacement".utf8).write(to: f.file(source.relativePath), options: .atomic)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: f.library).get()
        XCTAssertFalse(preview.plan.matchesSnapshot(snapshot))
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: false)
        model.confirm { XCTFail("Stale preview confirmed") }
        await model.task?.value
        XCTAssertNil(model.impact)
        XCTAssertEqual(model.destination, "West/Ridge.md")
        XCTAssertEqual(model.error, "The library changed. Nothing was renamed. Check the links again.")
    }

    func testDeepMarkdownDisablesRepairsButStillChecksRevision() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Nested.md", String(repeating: "> ", count: 60) + "[plan](West/Brief.md)")
        let impact = try LinkImpact(plan: f.plan())
        XCTAssertEqual(impact.skippedItems, [.init(path: "Nested.md", reason: .incompleteMarkdown)])
        XCTAssertEqual(impact.checkedDocumentCount, 4)
        XCTAssertFalse(impact.rows.isEmpty)
        XCTAssertTrue(impact.rows.allSatisfy { $0.replacement == nil })
        XCTAssertNoThrow(try impact.validate())
        try f.write("Nested.md", "Edited")
        XCTAssertThrowsError(try impact.validate())
    }

    func testLockedConflictReopensReviewWithNameAndNoStaleChoices() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let store = try await makeBaselinedStore(for: f)
        defer { store.shutdownMonitoring() }
        let model = MoveReview(
            store: store, library: f.library,
            source: DocumentID(libraryID: f.library.id, relativePath: "West/Brief.md"),
            directory: "West", rename: true
        )
        model.stem = "Ridge"
        model.impact = try LinkImpact(plan: f.plan())
        try f.write("Another.md", "[[Brief]]")
        var presentations = 0
        let result = try await model.reviewAndCommit {
            presentations += 1
            guard presentations == 1 else {
                XCTAssertEqual(model.destination, "West/Ridge.md")
                XCTAssertNil(model.impact)
                XCTAssertTrue(model.repairs.isEmpty)
                XCTAssertEqual(model.error, "“Another.md” changed. Nothing was renamed. Check the links again.")
                return false
            }
            return true
        } commit: { impact, repairs in
            try impact.execute(repairs, stateURL: f.state)
        }
        XCTAssertNil(result)
        XCTAssertEqual(presentations, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
    }

    func testConfirmedRepairReopensAfterALateEditAndOnlyMovesOnRetry() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let store = AppStore(persistence: PersistenceStore(fileURL: f.state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let scanner = LibrarySnapshotScanner()
        let snapshot = try await scanner.scanSnapshot(for: f.library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        let source = DocumentID(libraryID: f.library.id, relativePath: "West/Brief.md")
        store.toggleFavorite(source)
        let model = MoveReview(store: store, library: f.library, source: source, directory: "West", rename: true)
        model.stem = "Ridge"
        let route = "Journal/Route.md"
        let revised = try f.read(route) + "New observation.\n"
        var reviews = 0
        let result = try await model.reviewAndCommit {
            reviews += 1
            guard reviews <= 2 else { return false }
            if reviews == 2 {
                XCTAssertEqual(model.stem, "Ridge")
                XCTAssertNil(model.impact)
                XCTAssertTrue(model.repairs.isEmpty)
                XCTAssertEqual(model.error, "“Journal/Route.md” changed. Nothing was renamed. Check the links again and reselect any updates.")
                XCTAssertTrue(FileManager.default.fileExists(atPath: f.file(source.relativePath).path))
                XCTAssertEqual(try? f.read(route), revised)
            }
            model.review()
            await model.task?.value
            guard let preview = model.impact, let update = preview.rows.first(where: { $0.source == route && $0.replacement != nil }) else {
                XCTFail("Expected a fresh preview with an optional repair.")
                return false
            }
            model.repairs.insert(update.id)
            var confirmed = false
            model.confirm { confirmed = true }
            await model.task?.value
            return confirmed
        } commit: { preview, selection in
            if reviews == 1 { try f.write(route, revised) }
            return try preview.execute(selection, stateURL: f.state)
        }
        let completed = try XCTUnwrap(result)
        XCTAssertEqual(reviews, 2)
        XCTAssertEqual(completed.outcome.remaining, [])
        XCTAssertEqual(try f.read(route), revised.replacingOccurrences(of: "Brief.md", with: "Ridge.md"))
        store.remapSelection(completed.impact.plan)
        let latest = try await scanner.scanSnapshot(for: f.library).get()
        await store.applySuccessfulSnapshot(latest, reconciliation: nil, isInitialBaseline: false)
        XCTAssertTrue(store.isFavorite(DocumentID(libraryID: f.library.id, relativePath: "West/Ridge.md")))
    }

    func testLibraryChangeBeforeCommitKeepsMoveDestinationAndCanCancel() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let store = try await makeBaselinedStore(for: f)
        defer { store.shutdownMonitoring() }
        let source = DocumentID(libraryID: f.library.id, relativePath: "West/Brief.md")
        let model = MoveReview(store: store, library: f.library, source: source, directory: "Journal", rename: false)
        let preview = try LinkImpact(plan: f.plan(source.relativePath, "Journal/Brief.md"))
        model.impact = preview
        model.repairs.insert(try XCTUnwrap(preview.rows.first { $0.replacement != nil }).id)
        var reviews = 0
        let result = try await model.reviewAndCommit {
            reviews += 1
            return reviews == 1
        } commit: { _, _ in
            throw ItemOperationError.changed
        }
        XCTAssertNil(result)
        XCTAssertEqual(reviews, 2)
        XCTAssertEqual(model.destination, "Journal/Brief.md")
        XCTAssertNil(model.impact)
        XCTAssertTrue(model.repairs.isEmpty)
        XCTAssertEqual(model.error, "The library changed. Nothing moved. Check the links again and reselect any updates.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file(source.relativePath).path))
    }

    func testConcurrentEditStopsBeforeMove() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let impact = try LinkImpact(plan: f.plan())
        try f.write("Journal/Route.md", "Newer")
        XCTAssertThrowsError(try impact.execute(Set(impact.rows.map(\.id)), stateURL: f.state))
        XCTAssertEqual(try f.read("Journal/Route.md"), "Newer")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
    }

    func testLaterConflictListsUnfinishedRepairsWithoutRollingBackMove() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("A.md", "[First](West/Brief.md)")
        let impact = try LinkImpact(plan: f.plan())
        let result = try impact.execute(Set(impact.rows.map(\.id)), stateURL: f.state, openNote: "Journal/Route.md") {
            try f.write("Journal/Route.md", "Newer")
        }
        XCTAssertEqual(result.remaining, ["Journal/Route.md"])
        XCTAssertNil(result.openNote)
        XCTAssertTrue(try f.read("A.md").contains("Ridge.md"))
        XCTAssertEqual(try f.read("Journal/Route.md"), "Newer")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Ridge.md").path))
    }

    func testMoveFolderAndRelativeRetarget() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("East/Exit.md", "East")
        try f.write("Exit.md", "West")
        try f.write("West/Trail.md", "[Exit](../Exit.md) [Brief](Brief.md) [[./Brief]]")
        let impact = try LinkImpact(plan: f.plan("West", "East/West"))
        let row = try XCTUnwrap(impact.rows.first { $0.link == "../Exit.md" })
        XCTAssertEqual(row.before, ["Exit.md"])
        XCTAssertEqual(row.after, ["East/Exit.md"])
        XCTAssertNil(row.replacement)
        XCTAssertEqual(impact.rows.filter { $0.source == "West/Trail.md" && $0.kind == .unchanged }.count, 2)
        XCTAssertEqual(try impact.execute([], stateURL: f.state).remaining, [])
        XCTAssertTrue(try f.read("Journal/Route.md").contains("../West/Brief.md"))
    }

    func testAmbiguousExtensionlessAndRepeatedLiteralStayManual() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("West/Brief.markdown", "Other")
        try f.write("Journal/Route.md", "[Choice](../West/Brief) [Link](../West/Brief.md) `[code](../West/Brief.md)`")
        let impact = try LinkImpact(plan: f.plan())
        XCTAssertEqual(impact.rows.first { $0.link == "../West/Brief" }?.before.count, 2)
        let repeated = try XCTUnwrap(impact.rows.first { $0.source == "Journal/Route.md" && $0.link == "../West/Brief.md" })
        XCTAssertEqual(repeated.kind, .broken)
        XCTAssertTrue(impact.rows.allSatisfy { $0.replacement == nil })
    }

    func testPortablePathsAndRootPathsResolveAfterRename() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.file("Journal/Days"), withIntermediateDirectories: true)
        let note = "Journal/Days/Route.md"
        try f.write(note, "[Near](../../West/Brief.md?view=full#first-light) [Root](/West/Brief.md#first-light)")
        let target = "West/雪 Peak.md"
        let impact = try LinkImpact(plan: f.plan("West/Brief.md", target))
        let rows = impact.rows.filter { $0.source == note }
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(try impact.execute(Set(rows.map(\.id)), stateURL: f.state).remaining, [])
        let source = DocumentID(libraryID: f.library.id, relativePath: note)
        for row in rows {
            let href = try XCTUnwrap(row.replacement)
            XCTAssertTrue(href.hasPrefix(row.link.hasPrefix("/") ? "/West/" : "../../West/"))
            XCTAssertTrue(href.contains("%20Peak.md"))
            XCTAssertTrue(try f.read(note).contains(href))
            XCTAssertEqual(LibraryFileSystem.resolveLink(href: href, from: source, in: f.library),
                           .libraryDocument(DocumentID(libraryID: f.library.id, relativePath: target), fragment: "first-light"))
        }
        XCTAssertTrue(try f.read(note).contains("?view=full#first-light"))
    }

    func testAttachmentEmbedFollowsImageInsteadOfMatchingNoteStem() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("West/map.png", "image")
        try f.write("West/map.png.md", "# Map")
        try f.write("Links.md", "![[West/map.png]] and [[West/map.png]]")
        let impact = try LinkImpact(plan: f.plan("West", "Hill"))
        let links = impact.rows.filter { $0.source == "Links.md" }
        XCTAssertEqual(links.flatMap(\.before).sorted(), ["West/map.png", "West/map.png.md"])
    }

    func testImagesAndAttachmentsArePreviewOnly() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("West/map.png", "image")
        try f.write("West/files.pdf", "attachment")
        try f.write("Links.md", "![Map](West/map.png) [Files](West/files.pdf)")
        try f.write("Index.html", "<img src=\"West/map.png\">")
        let impact = try LinkImpact(plan: f.plan("West", "Hill"))
        let rows = impact.rows.filter { $0.source == "Links.md" || $0.source == "Index.html" }
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.allSatisfy { $0.kind == .broken && $0.replacement == nil })
    }

    func testNewReferenceInvalidatesUnrepairedMove() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let impact = try LinkImpact(plan: f.plan())
        try f.write("Another.md", "[[Brief]]")
        XCTAssertThrowsError(try impact.execute([], stateURL: f.state))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
    }

    func testReferenceAndMatchingCodeAreNotOffered() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Journal/Route.md", "[plan][p]\n\n[p]: ../West/Brief.md\n\n`[x](../West/Brief.md)`")
        let impact = try LinkImpact(plan: f.plan())
        let row = try XCTUnwrap(impact.rows.first { $0.source == "Journal/Route.md" })
        XCTAssertNil(row.replacement)
    }

    func testEquivalentSpellingBlocksLinkRepairForCurrentAndBetaDrafts() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let path = "Journal/Résumé café.md"
        let original = "[Brief](../West/Brief.md)"
        try f.write(path, original)
        let impact = try LinkImpact(plan: f.plan())
        let row = try XCTUnwrap(impact.rows.first { $0.source == path })
        let id = DocumentID(libraryID: f.library.id, relativePath: "Journal/Résumé cafe\u{301}.md")
        let drafts = EditorDraftStore(stateURL: f.state)
        try await drafts.save(EditorDraft(documentID: id, baseRawData: Data(original.utf8), editedText: "Draft"))
        XCTAssertNotNil(row.replacement)
        func checkDraftBlocksRepair(line: UInt = #line) {
            XCTAssertThrowsError(try impact.execute([row.id], stateURL: f.state), line: line) { error in
                XCTAssertEqual((error as? EditorDraftStore.RepairDraft)?.path, path, "\(error)", line: line)
            }
        }
        checkDraftBlocksRepair()
        let beta = drafts.draftsDirectoryURL.appendingPathComponent(EditorDraftStore.betaFileName(for: id))
        try FileManager.default.moveItem(at: drafts.draftFileURL(for: id), to: beta)
        checkDraftBlocksRepair()
        XCTAssertEqual(try f.read(path), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))

        // Only the draft stood in the way.
        try FileManager.default.removeItem(at: beta)
        XCTAssertEqual(try impact.execute([row.id], stateURL: f.state).remaining, [])
        XCTAssertEqual(try f.read(path), "[Brief](../West/Ridge.md)")
    }

    func testASCIIEquivalentBetaDraftsBlockLinkRepairAndTagRename() async throws {
        for (legacy, path) in [("\u{212A}.md", "K.md"), ("\u{037E}.md", ";.md"), ("\u{1FEF}.md", "`.md")] {
            let f = try Fixture()
            defer { f.cleanup() }
            let original = "#travel [Brief](West/Brief.md)"
            try f.write(path, original)
            try f.write("Other.md", "#travel")
            let impact = try LinkImpact(plan: f.plan())
            let row = try XCTUnwrap(impact.rows.first { $0.source == path && $0.replacement != nil })
            let id = DocumentID(libraryID: f.library.id, relativePath: legacy)
            XCTAssertEqual(id, DocumentID(libraryID: f.library.id, relativePath: path))
            let drafts = EditorDraftStore(stateURL: f.state)
            try await drafts.save(EditorDraft(documentID: id, baseRawData: Data(original.utf8), editedText: "Private"))
            let beta = drafts.draftsDirectoryURL.appendingPathComponent(EditorDraftStore.betaFileName(for: id))
            try FileManager.default.moveItem(at: drafts.draftFileURL(for: id), to: beta)
            let bytes = try Data(contentsOf: beta)

            let rename = try XCTUnwrap(TagRename(from: "travel", to: "trips"))
            let preview = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
            XCTAssertEqual(preview.skipped[path], "Unsaved changes")
            XCTAssertEqual(preview.rows.map(\.id), ["Other.md"])
            XCTAssertThrowsError(try impact.execute([row.id], stateURL: f.state)) { error in
                XCTAssertEqual((error as? EditorDraftStore.RepairDraft)?.path, path)
            }
            XCTAssertEqual(try f.read(path), original)
            XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
            _ = try preview.apply(stateURL: f.state, openNote: nil)
            XCTAssertEqual(try f.read("Other.md"), "#trips")
            XCTAssertEqual(try f.read(path), original)
            XCTAssertEqual(try Data(contentsOf: beta), bytes)
        }
    }

    func testLateDraftStopsSelectedRepairBeforeMove() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let impact = try LinkImpact(plan: f.plan())
        let id = DocumentID(libraryID: f.library.id, relativePath: "Journal/Route.md")
        let draft = EditorDraft(documentID: id, baseRawData: try Data(contentsOf: f.file(id.relativePath)), editedText: "New draft")
        let drafts = EditorDraftStore(stateURL: f.state)
        _ = try await drafts.save(draft)
        XCTAssertThrowsError(try impact.execute(Set(impact.rows.map(\.id)), stateURL: f.state))
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
        let recovered = await drafts.loadDraft(for: id)
        XCTAssertEqual(recovered?.editedText, "New draft")
    }

    func testReplacingReferrerWithSymlinkCannotWriteOutside() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let impact = try LinkImpact(plan: f.plan())
        let route = f.file("Journal/Route.md")
        let external = f.base.appendingPathComponent("Outside.md")
        let original = try Data(contentsOf: route)
        try FileManager.default.moveItem(at: route, to: external)
        try FileManager.default.createSymbolicLink(at: route, withDestinationURL: external)
        XCTAssertThrowsError(try impact.execute(Set(impact.rows.map(\.id)), stateURL: f.state))
        XCTAssertEqual(try Data(contentsOf: external), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
    }

    func testSheetCorrectsCollisionAndBlocksDraft() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("West/Other.md", "Other")
        let store = try await makeBaselinedStore(for: f)
        defer { store.shutdownMonitoring() }
        func model(_ path: String) -> MoveReview {
            let id = DocumentID(libraryID: f.library.id, relativePath: path)
            return MoveReview(store: store, library: f.library, source: id, directory: id.directoryPath, rename: true)
        }
        XCTAssertEqual(model("West").suffix, "")
        let sheet = model("West/Brief.md")
        XCTAssertEqual(sheet.stem, "Brief")
        sheet.stem = "Other"
        sheet.review()
        await sheet.task?.value
        XCTAssertNotNil(sheet.error)
        XCTAssertEqual(sheet.stem, "Other")
        sheet.stem = "Ridge"
        XCTAssertEqual(sheet.destination, "West/Ridge.md")
        sheet.review()
        await sheet.task?.value
        let impact = try XCTUnwrap(sheet.impact, sheet.error ?? "")
        sheet.repairs = Set(impact.rows.map(\.id))
        let id = DocumentID(libraryID: f.library.id, relativePath: "Journal/Route.md")
        _ = try await store.editorDraftStore.save(EditorDraft(documentID: id, baseRawData: Data(f.read(id.relativePath).utf8), editedText: "Draft"))
        sheet.confirm { XCTFail("Unexpected write") }
        await sheet.task?.value
        XCTAssertTrue(sheet.error?.contains("unsaved changes") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
    }

    func testMoveReviewWordingForCheckLinksConflictsAndInvalidNames() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("West/Cove.md", "Existing")
        let store = try await makeBaselinedStore(for: f)
        defer { store.shutdownMonitoring() }

        let id = DocumentID(libraryID: f.library.id, relativePath: "West/Brief.md")
        let review = MoveReview(store: store, library: f.library, source: id, directory: "West", rename: true)
        XCTAssertEqual(review.primaryActionTitle, "Check Links")

        review.stem = "Cove"
        review.review()
        await review.task?.value
        XCTAssertEqual(review.error, "“Cove.md” is taken in West. Choose another name.")

        let archivedHistory = DocumentID(libraryID: f.library.id, relativePath: "West/Reserved.md")
        let anchor = TextQuoteAnchor(quote: "Old", prefix: "", suffix: "", anchoredRevision: "rev-1", surface: .markdownSource, utf16Range: NSRange(location: 0, length: 3))
        _ = try await store.privateNoteStore.createNote(documentID: archivedHistory, anchor: anchor)
        review.stem = "Reserved"
        review.review()
        await review.task?.value
        XCTAssertEqual(
            review.error,
            "Earlier review or reading history in Neon Ink still uses “Reserved.md” in West. Choose another name."
        )

        review.stem = "Sub/Dusk"
        review.review()
        await review.task?.value
        XCTAssertEqual(review.error, "Leave out the slash. We’ll keep .md.")

        review.stem = ".Dusk"
        review.review()
        await review.task?.value
        XCTAssertEqual(review.error, "Names can’t start with a period. We’ll keep .md.")

        review.stem = String(repeating: "a", count: 260)
        review.review()
        await review.task?.value
        XCTAssertEqual(review.error, "Use a shorter name. We’ll keep .md.")

        let folderReview = MoveReview(
            store: store,
            library: f.library,
            source: DocumentID(libraryID: f.library.id, relativePath: "West"),
            directory: "West",
            rename: false
        )
        XCTAssertEqual(folderReview.invalidMessage(for: .insideSelf("West")), "Choose a folder outside “West”.")
    }

    func testLinkPreviewCopyDynamicSummaryWrongFileAndAnnouncements() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try FileManager.default.createDirectory(at: f.file("Trips"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: f.file("Archive"), withIntermediateDirectories: true)
        try f.write("Trips/Cove.md", "# Trips Cove")
        try f.write("Archive/Cove.md", "# Archive Cove")
        try f.write("Trips/Blue Hour.md", "---\naliases: [Dusk]\n---\n[Cove](Cove.md)")
        try f.write("Alias.md", "[[Dusk]]")
        try f.write("Start.md", "[First](Trips/Blue%20Hour.md#intro) and [Second](Trips/Blue%20Hour.md#outro) and [[Blue Hour]]")
        try f.write("Notes.md", "[Third](Trips/Blue%20Hour.md)")
        try f.write("BrokenBefore.md", "[Future](Archive/100%25%20Caf%C3%A9%20Blue%20Hour.md)")

        let plan = try f.plan("Trips/Blue Hour.md", "Archive/100% Café Blue Hour.md")
        let impact = try LinkImpact(plan: plan)

        XCTAssertEqual(LinkImpactPresentation.sectionHeader(for: .broken, count: 1), "Without an update, 1 link would stop working")
        XCTAssertEqual(LinkImpactPresentation.sectionHeader(for: .broken, count: 3), "Without updates, 3 links would stop working")

        let wrongFileRow = try XCTUnwrap(impact.rows.first { $0.source == "Trips/Blue Hour.md" && $0.kind == .changed })
        XCTAssertEqual(LinkImpactPresentation.rowStatus(for: wrongFileRow, rename: false), "This link would open a different note.")
        XCTAssertEqual(LinkImpactPresentation.beforeDetail(for: wrongFileRow), "Now → Trips/Cove.md")
        XCTAssertEqual(LinkImpactPresentation.afterDetail(for: wrongFileRow, rename: false), "After moving → Archive/Cove.md")
        XCTAssertEqual(LinkImpactPresentation.manualNote(for: wrongFileRow), "You’ll need to update this link yourself.")

        let newlyResolvedRow = try XCTUnwrap(impact.rows.first { $0.source == "BrokenBefore.md" })
        XCTAssertTrue(newlyResolvedRow.before.isEmpty)
        XCTAssertEqual(newlyResolvedRow.after, ["Archive/100% Café Blue Hour.md"])
        XCTAssertTrue(LinkImpactPresentation.rowStatus(for: newlyResolvedRow, rename: false).contains("currently broken"))
        XCTAssertEqual(LinkImpactPresentation.beforeDetail(for: newlyResolvedRow), "Now → No matching file (already broken)")

        let wikiRow = try XCTUnwrap(impact.rows.first { $0.link == "[[Blue Hour]]" })
        XCTAssertNil(wikiRow.replacement)
        XCTAssertEqual(
            LinkImpactPresentation.rowStatus(for: wikiRow, rename: true),
            "[[Blue Hour]] won’t open after the rename. You’ll need to update this link yourself."
        )
        XCTAssertEqual(
            LinkImpactPresentation.rowStatus(for: wikiRow, rename: false),
            "[[Blue Hour]] won’t open after the move. You’ll need to update this link yourself."
        )

        let introRow = try XCTUnwrap(impact.rows.first { $0.source == "Start.md" && $0.link.contains("#intro") })
        XCTAssertEqual(introRow.targetPath, "Archive/100% Café Blue Hour.md")
        XCTAssertEqual(introRow.replacement, "Archive/100%25%20Caf%C3%A9%20Blue%20Hour.md#intro")
        XCTAssertEqual(LinkImpactPresentation.rowStatus(for: introRow, rename: false), "Without an update, this link won’t open.")
        XCTAssertEqual(
            LinkImpactPresentation.checkboxTitle(for: introRow),
            "Update this link in Start.md to open Archive/100% Café Blue Hour.md#intro"
        )
        XCTAssertEqual(
            LinkImpactPresentation.checkboxHint(for: introRow),
            "Edits the saved note. Choose Link Details to see the exact change."
        )

        let outroRow = try XCTUnwrap(impact.rows.first { $0.source == "Start.md" && $0.link.contains("#outro") })
        let notesRow = try XCTUnwrap(impact.rows.first { $0.source == "Notes.md" && $0.replacement != nil })

        XCTAssertEqual(LinkImpactPresentation.primaryActionTitle(verb: "Move", impact: impact, repairs: []), "Move")
        XCTAssertEqual(LinkImpactPresentation.primaryActionTitle(verb: "Move", impact: impact, repairs: [introRow.id]), "Move & Update")
        XCTAssertEqual(LinkImpactPresentation.primaryActionTitle(verb: "Rename", impact: impact, repairs: [introRow.id]), "Rename & Update")

        let zeroSummary = try XCTUnwrap(LinkImpactPresentation.selectionSummary(for: impact, repairs: []))
        XCTAssertTrue(zeroSummary.contains("No links selected."))
        XCTAssertTrue(zeroSummary.contains("approval"))

        let oneSummary = try XCTUnwrap(LinkImpactPresentation.selectionSummary(for: impact, repairs: [introRow.id]))
        XCTAssertTrue(oneSummary.hasPrefix("We’ll update 1 link in Start.md. This clears any approval on that note."))
        XCTAssertTrue(oneSummary.contains("Check the other"))

        let twoSameNoteSummary = try XCTUnwrap(LinkImpactPresentation.selectionSummary(for: impact, repairs: [introRow.id, outroRow.id]))
        XCTAssertTrue(twoSameNoteSummary.hasPrefix("We’ll update 2 links in Start.md. This clears any approval on that note."))

        let twoNotesSummary = try XCTUnwrap(LinkImpactPresentation.selectionSummary(for: impact, repairs: [introRow.id, notesRow.id]))
        XCTAssertTrue(twoNotesSummary.contains("We’ll update 2 links in 2 notes"))
        XCTAssertTrue(twoNotesSummary.contains("Notes.md"))
        XCTAssertTrue(twoNotesSummary.contains("Start.md"))
        XCTAssertTrue(twoNotesSummary.contains("This clears any approval on those notes."))

        XCTAssertEqual(impact.rows.first { $0.source == "Alias.md" }?.kind, .unchanged)
        XCTAssertEqual(LinkImpactPresentation.previewAnnouncement(for: impact), "Link preview ready. 6 links would change.")
    }

    func testIncompletePreviewStalePreflightAndPartialRenameAlert() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("A.md", "[First](West/Brief.md)")
        try f.write("Cloud.md", "Cloud content")
        let store = try await makeBaselinedStore(for: f)
        defer { store.shutdownMonitoring() }

        let cloudProvider = ICloudDrive(
            metadata: { url in
                if url.lastPathComponent == "Cloud.md" {
                    return ICloudMetadata(isUbiquitous: true, availability: .cloudOnly)
                }
                return ICloudMetadata(isUbiquitous: false, availability: .local)
            },
            startDownload: { _ in XCTFail("Preview must not start a download") }
        )
        let incompleteImpact = try ICloudDrive.$current.withValue(cloudProvider) {
            try LinkImpact(plan: f.plan())
        }
        XCTAssertEqual(incompleteImpact.skippedItems, [.init(path: "Cloud.md", reason: .notDownloaded)])
        XCTAssertEqual(incompleteImpact.checkedDocumentCount, 5)
        let localLink = try XCTUnwrap(incompleteImpact.rows.first { $0.source == "A.md" })
        XCTAssertEqual(localLink.kind, .broken)
        XCTAssertEqual(localLink.before, ["West/Brief.md"])
        XCTAssertTrue(incompleteImpact.rows.allSatisfy { $0.replacement == nil })
        XCTAssertEqual(
            LinkImpactPresentation.incompleteSummary(for: incompleteImpact, rename: true),
            "We couldn’t check 1 file. You can still rename this item, but you’ll need to update links yourself."
        )
        XCTAssertEqual(
            LinkImpactPresentation.incompleteSummary(for: incompleteImpact, rename: false),
            "We couldn’t check 1 file. You can still move this item, but you’ll need to update links yourself."
        )
        XCTAssertTrue(LinkImpactPresentation.previewAnnouncement(for: incompleteImpact).contains("1 file couldn’t be checked, so automatic updates are off."))

        try f.write("Standalone.md", "No links here")
        let cleanIncomplete = try ICloudDrive.$current.withValue(cloudProvider) {
            try LinkImpact(plan: f.plan("Standalone.md", "Standalone2.md"))
        }
        XCTAssertTrue(cleanIncomplete.rows.isEmpty)
        XCTAssertEqual(
            LinkImpactPresentation.emptyMessage(for: cleanIncomplete),
            "No link changes found in the 6 files we could check."
        )
        XCTAssertEqual(
            LinkImpactPresentation.previewAnnouncement(for: cleanIncomplete),
            "Link preview ready. No changes found in the links we checked. 1 file couldn’t be checked, so automatic updates are off."
        )

        let renameSheet = MoveReview(
            store: store,
            library: f.library,
            source: DocumentID(libraryID: f.library.id, relativePath: "West/Brief.md"),
            directory: "West",
            rename: true
        )
        renameSheet.stem = "Ridge"
        renameSheet.review()
        await renameSheet.task?.value
        let impact = try XCTUnwrap(renameSheet.impact)
        let repairRow = try XCTUnwrap(impact.rows.first { $0.source == "Journal/Route.md" && $0.replacement != nil })
        renameSheet.repairs = [repairRow.id]
        try f.write("Journal/Route.md", "Edited externally")
        renameSheet.confirm { XCTFail("Stale preview must not commit") }
        await renameSheet.task?.value
        XCTAssertNil(renameSheet.impact)
        XCTAssertTrue(renameSheet.repairs.isEmpty)
        XCTAssertEqual(
            renameSheet.error,
            "“Journal/Route.md” changed. Nothing was renamed. Check the links again and reselect any updates."
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))

        try f.write("Journal/Route.md", "🌄 [The western plan](../West/Brief.md#first-light)\r\n")
        let freshImpact = try LinkImpact(plan: f.plan())
        let allRepairs = Set(freshImpact.rows.compactMap { $0.replacement != nil ? $0.id : nil })
        let outcome = try freshImpact.execute(allRepairs, stateURL: f.state) {
            try f.write("Journal/Route.md", "Changed right after rename")
        }
        XCTAssertEqual(outcome.remaining, ["Journal/Route.md"])
        XCTAssertEqual(outcome.failureReasons["Journal/Route.md"], "Changed on disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Ridge.md").path))

        let renameAlert = store.remainingLinksAlert(
            plan: freshImpact.plan,
            rename: true,
            remaining: outcome.remaining,
            failureReasons: outcome.failureReasons,
            pending: freshImpact.selected(allRepairs)
        )
        XCTAssertEqual(renameAlert.messageText, "Renamed to “Ridge.md”. We couldn’t update every selected link.")
        XCTAssertEqual(renameAlert.informativeText, "Check the notes below and update those links yourself.")
        XCTAssertEqual(renameAlert.buttons.map(\.title), ["Open First Note", "Close"])
        let details = try XCTUnwrap((renameAlert.accessoryView as? NSScrollView)?.documentView as? NSTextView).string
        XCTAssertTrue(details.contains("Journal/Route.md — Changed on disk"))
        XCTAssertFalse(details.contains("A.md"))

        let moveAlert = store.remainingLinksAlert(
            plan: freshImpact.plan,
            rename: false,
            remaining: outcome.remaining,
            failureReasons: outcome.failureReasons,
            pending: freshImpact.selected(allRepairs)
        )
        XCTAssertEqual(moveAlert.messageText, "Moved to “West/Ridge.md”. We couldn’t update every selected link.")
    }
}
