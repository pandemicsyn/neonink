import AppKit
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class TagLinkTests: XCTestCase {
    func testSuggestionsCanOpenTheIndexWithoutConsumingRecovery() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("Journal")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path)
        let db = base.appendingPathComponent("notes.sqlite")
        try "Daybreak #film".write(to: root.appendingPathComponent("Sun.md"), atomically: true, encoding: .utf8)
        do {
            let index = try SearchIndex(databaseURL: db)
            _ = try await index.syncLibrary(library)
        }
        let coordinator = SearchIndexCoordinator(databaseURL: db)
        let suggestions = try await coordinator.tagSuggestions(in: [library])
        XCTAssertEqual(suggestions, [TagSuggestion(name: "film", count: 1)])

        let corrupt = base.appendingPathComponent("damaged.sqlite")
        try Data("damaged index".utf8).write(to: corrupt)
        let recovery = SearchIndexCoordinator(databaseURL: corrupt)
        let stale = try await recovery.tagSuggestions(in: [library])
        XCTAssertTrue(stale.isEmpty)
        let first = try await recovery.openIndex()
        let second = try await recovery.openIndex()
        XCTAssertTrue(first.didRecoverFromCorruption)
        XCTAssertFalse(second.didRecoverFromCorruption)
    }

    private func tagLabels(in text: NSAttributedString) -> [String] {
        var labels: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL, let tag = TagLink.decode(url.absoluteString) else { return }
            labels.append(tag)
            XCTAssertEqual((text.string as NSString).substring(with: range), "#" + tag)
        }
        return labels
    }

    func testEscapedEntitiesKeepFollowingTagsInIndexReadAndLivePreview() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Entities.md")
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let markup = LivePreviewMarkup(theme: theme)
        var lines: [String] = []
        var expected: [String] = []
        for count in 1...4 {
            let slashes = String(repeating: "\\", count: count)
            for (entity, name) in [("&#39;", "quote"), ("&num;", "number"), ("&#x23;", "hex")] {
                let tag = name + String(count)
                let line = "Write " + slashes + entity + "literal for #" + tag
                lines.append(line)
                expected.append(tag)
                let offset = (line as NSString).range(of: "#" + tag).location
                XCTAssertEqual(markup.link(in: line, at: offset).flatMap(TagLink.decode), tag, line)
                XCTAssertNil(markup.link(in: line, at: (line as NSString).range(of: "literal").location), line)
            }
        }
        try lines.joined(separator: "\n\n").write(to: root.appendingPathComponent(id.relativePath), atomically: true, encoding: .utf8)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        _ = try await index.syncLibrary(library)
        let counts = try await index.tagCounts(in: [library])
        XCTAssertEqual(counts, Dictionary(uniqueKeysWithValues: expected.map { ($0, 1) }))

        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: theme, contentWidth: 600)
        let text = rendered.attributedString
        let labels = tagLabels(in: text)
        XCTAssertEqual(labels, expected)
    }

    func testReadAndLiveUseOnlyProseAndKeepText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Daybreak.md")
        let source = "🌊 \\#literal #travel/iceland `#code` [#label](a.md) [[Note#Heading]] **#東京** #123 C#sharp"
        let escaped = ##"🌊 #foo\_bar #foo\-bar #foo\/bar \#plain"##
        let combined = #"It&#39;s #foo\_bar &num;fake"#
        let full = source + "\n\n" + escaped + "\n\n" + combined + "\n\nIt&#39;s #light &num;fake #tra&#118;el [[Note]]#skip #dark\n| Place |\n| --- |\n| [link](?neonink-tag=Y29hc3Q=) `#coast` |\n| #coast |"
        try full.write(to: root.appendingPathComponent(id.relativePath), atomically: true, encoding: .utf8)
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: theme, contentWidth: 600)
        let text = rendered.attributedString
        XCTAssertTrue(text.string.contains("#literal #travel/iceland"))
        let code = (text.string as NSString).range(of: "#coast")
        XCTAssertNotEqual(code.location, (text.string as NSString).range(of: "#coast", options: .backwards).location)
        if code.location != NSNotFound { XCTAssertNil(text.attribute(.link, at: code.location, effectiveRange: nil)) }
        let labels = tagLabels(in: text)
        let decoded = ["foo_bar", "foo-bar", "foo/bar"]
        XCTAssertEqual(labels, ["travel/iceland", "東京"] + decoded + ["foo_bar", "light", "travel", "dark", "coast"])
        let markup = LivePreviewMarkup(theme: theme)
        for (line, tags) in [(escaped, decoded), (combined, ["foo_bar"])] {
            XCTAssertEqual(MarkdownMetadata.extract(from: line).tags, tags)
            for tag in tags {
                let spelling = "#foo\\" + String(tag.dropFirst(3))
                let range = NSRange(try XCTUnwrap(line.range(of: spelling)), in: line)
                for offset in range.location..<NSMaxRange(range) {
                    XCTAssertEqual(markup.link(in: line, at: offset).flatMap(TagLink.decode), tag)
                }
                XCTAssertNil(markup.link(in: line, at: NSMaxRange(range)))
            }
            XCTAssertNil(markup.link(in: line, at: line.utf16.count - 1))
        }
        let entity = "#tra&#118;el"
        XCTAssertEqual(MarkdownMetadata.extract(from: entity).tags, ["travel"])
        for offset in [0, entity.utf16.count - 1] {
            XCTAssertEqual(markup.link(in: entity, at: offset).flatMap(TagLink.decode), "travel")
        }
        for name in ["travel/iceland", "東京"] + ["literal", "code", "123", "sharp", "label"] {
            let offset = (source as NSString).range(of: "#" + name).location
            XCTAssertEqual(markup.link(in: source, at: offset).flatMap(TagLink.decode), labels.contains(name) ? name : nil)
        }
    }
}
