import AppKit
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LinkImpactTests: XCTestCase {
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
            try PersistenceStore(fileURL: state).save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id), currentDocument: nil, appearance: .default, libraryBaselines: [:]))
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
        let store = AppStore(persistence: PersistenceStore(fileURL: f.state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: f.library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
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
        XCTAssertTrue(sheet.error?.contains("draft") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file("West/Brief.md").path))
    }
}
