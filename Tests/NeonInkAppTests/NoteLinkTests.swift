import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkLinks
import XCTest

@MainActor
final class NoteLinkTests: XCTestCase {
    func testCommandAndCodec() throws {
        let title = "C++ & Café? #1 / 東京 = 100% 👩‍💻"
        let cwd = URL(filePath: "/Users/test/My Project", directoryHint: .isDirectory)
        let link = try XCTUnwrap(NoteLink.command(["open", "./a #+&%.md", "--heading", title], cwd: cwd))
        XCTAssertEqual(NoteLink(link), NoteLink(library: nil, path: "/Users/test/My Project/a #+&%.md", heading: .init(title: title)))
        XCTAssertTrue(link.absoluteString.contains("%2B"))
        for heading in ["--help", "--json", "a=b"] {
            let target = try XCTUnwrap(NoteLink.command(["open", "Guide.md", "--heading=" + heading], cwd: cwd))
            XCTAssertEqual(NoteLink(target)?.heading?.title, heading)
        }
        XCTAssertNil(NoteLink.command(["open", "Guide.md", "--heading="], cwd: cwd))
        for args in [[], ["review", "./a.md"], ["open", "https://host/a.md"], ["open", "a.html"], ["open", "./a.md", "--heading", ""]] {
            XCTAssertNil(NoteLink.command(args, cwd: cwd))
        }
    }

    func testParentAfterSymbolicLink() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let target = base.appendingPathComponent("Library/Sub/Deep", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: base.appendingPathComponent("Alias"), withDestinationURL: target)
        let url = try XCTUnwrap(NoteLink.command(["open", "Alias/../Plan.md"], cwd: base))
        let parent = LibraryFileSystem.canonicalDirectoryURL(for: target.deletingLastPathComponent())
        XCTAssertEqual(NoteLink(url)?.path, parent.appendingPathComponent("Plan.md").path)
    }

    func testInvalidURLs() throws {
        let id = UUID()
        XCTAssertNil(NoteLink(try XCTUnwrap(URL(string: "neonink://open?file=/x.md&library=\(id)&path=a.md"))))
        XCTAssertNil(NoteLink(library: id, path: "/\u{301}x.md", heading: nil).url)
        XCTAssertNotNil(NoteLink(library: id, path: "a/\u{301}x.md", heading: nil).url)
        for suffix in ["delete?file=/a.md", "open:12?file=/a.md", "a@open?file=/a.md", "open/a?file=/a.md",
                       "open?file=a.md", "open?file=//other/a.md", "open?file=/a/%2e%2e/b.md",
                       "open?file=/a.md&heading=x&heading=y", "open?file=/a.md&grant=true", "open?file=/a.md#x",
                       "open?file=/a%00.md", "open?file=/a.md&heading=x&occurrence=0&count=2",
                       "open?library=bad&path=a.md", "open?file=/a.md&path=b.md", "open?file=/a.html"] {
            XCTAssertNil(NoteLink(try XCTUnwrap(URL(string: "neonink://" + suffix))), suffix)
        }
    }

    func testQueueBeforeAndAfterBootstrap() async throws {
        let queue = FileOpenQueue()
        let urls = try ["one", "two", "three"].map { try XCTUnwrap(URL(string: "neonink://open?file=/\($0).md")) }
        var handled: [URL] = []
        queue.enqueue(Array(urls.prefix(2)))
        queue.install { url in
            await Task.yield()
            handled.append(url)
        }
        queue.enqueue([urls[2]])
        for _ in 0..<100 where handled.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(handled, urls)
    }

    func testConnectedLinks() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("Northlight", isDirectory: true)
        let folder = root.appendingPathComponent("Field Notes")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = "Field Notes/Expedition.md"
        let note = root.appendingPathComponent(path)
        let body = "# Autumn expedition\n\n## Route\n\n" + String(repeating: "Cross the river.\n\n", count: 1200) + "## Equipment\n\n## Route\n\n## Café & 休憩?\n"
        try body.write(to: note, atomically: true, encoding: .utf8)
        try "# Wrong".write(to: root.appendingPathComponent("Expedition.md"), atomically: true, encoding: .utf8)
        let outside = base.appendingPathComponent("Outside.md")
        try "# Private".write(to: outside, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: root.appendingPathComponent("Escape.md"), withDestinationURL: outside)
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        for _ in 0..<100 where store.latestSnapshotsByLibrary[library.id] == nil { try await Task.sleep(for: .milliseconds(30)) }
        let id = DocumentID(libraryID: library.id, relativePath: path)
        let url = try XCTUnwrap(NoteLink.command(["open", "./" + path, "--heading", "Café & 休憩?"], cwd: root))
        await store.openNoteLink(url)
        XCTAssertEqual(store.loadedDocument?.id, id)
        let last = try XCTUnwrap(store.renderedDocument?.headings.last)
        XCTAssertGreaterThan(last.range.location, 10000)
        XCTAssertEqual(store.pendingScrollTarget, .headingID(last.id))
        let copy = try XCTUnwrap(store.noteLink(for: id))
        XCTAssertFalse(copy.absoluteString.contains("Northlight"))
        XCTAssertEqual(NoteLink(copy)?.library, library.id)
        let second = try XCTUnwrap(store.renderedDocument?.headings.last(where: { $0.outline.title == "Route" }))
        let repeated = try XCTUnwrap(store.noteLink(for: id, heading: second.outline))
        store.openDocument(id, navigation: NavigationEntry(documentID: id, anchor: nil, mode: .read, linkHeading: NoteLink(repeated)?.heading))
        for _ in 0..<1000 {
            if store.isLoadingDocument || store.isRenderingDocument { break }
            await Task.yield()
        }
        XCTAssertTrue(store.isLoadingDocument || store.isRenderingDocument)
        store.reloadCurrentDocumentPreservingAnchor(for: id)
        await store.loadTask?.value
        await store.renderTask?.value
        XCTAssertEqual(store.pendingScrollTarget, .headingID(second.id))
        store.pendingScrollTarget = .characterOffset(0)
        await store.openNoteLink(repeated)
        XCTAssertEqual(store.pendingScrollTarget, .headingID(second.id))
        for title in ["Route", "Removed"] {
            let ambiguous = try XCTUnwrap(NoteLink(library: library.id, path: path, heading: .init(title: title)).url)
            store.banners.dismissBanner()
            store.hideInspector()
            store.selectedInspectorTab = .backlinks
            await store.openNoteLink(ambiguous)
            XCTAssertEqual(store.statusBanner?.kind, .warning, title)
            XCTAssertTrue(store.showOutline, title)
            XCTAssertEqual(store.selectedInspectorTab, .outline, title)
        }
        for path in [outside.path, root.appendingPathComponent("Escape.md").path, root.appendingPathComponent("Missing.md").path] {
            let invalid = try XCTUnwrap(NoteLink(library: nil, path: path, heading: nil).url)
            store.banners.dismissBanner()
            await store.openNoteLink(invalid)
            XCTAssertEqual(store.currentDocumentID, id)
            XCTAssertEqual(store.statusBanner?.kind, .warning, path)
        }
        store.offlineLibraryIDs.insert(id.libraryID)
        await store.openNoteLink(copy)
        XCTAssertTrue(store.statusBanner?.message.contains("offline") == true)
        store.offlineLibraryIDs.remove(id.libraryID)
        let editor = store.sourceEditor
        editor.beginEditing()
        for _ in 0..<100 where !editor.isEditing { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(editor.isEditing)
        editor.text = "Unsaved work"
        await store.openNoteLink(try XCTUnwrap(NoteLink(library: library.id, path: "Expedition.md", heading: nil).url))
        XCTAssertEqual(editor.text, "Unsaved work")
        XCTAssertEqual(store.currentDocumentID, id)
        XCTAssertEqual(store.libraries.count, 1)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), body)
    }
}
