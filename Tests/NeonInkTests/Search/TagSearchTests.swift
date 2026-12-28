import Foundation
@testable import NeonInkCore
import Testing

struct TagSearchTests {
    @Test func `prose and properties`() {
        let source = ##"""
        ---
        aliases:
          - "West, coast"
          - WEST, COAST
          - 'A second name'
        tags: [Travel/Iceland, "#café", travel/iceland] # comment
        other: "#hidden"
        ---
        # Field Notes

        #Travel/ICELAND, **#Light** and #東京. \#escaped #123 `#inline`
        [see](#fragment) https://example.org/#anchor [[Note#Heading]] C#sharp
        <!-- #comment -->

            #indented

        > ~~~swift
        > #code
        > ~~~

        - #late
        """##
        let metadata = MarkdownMetadata.extract(from: source)
        #expect(metadata.tags == ["Travel/Iceland", "café", "Light", "東京", "late"])
        #expect(metadata.aliases == ["West, coast", "A second name"])
        #expect(MarkdownMetadata.body(from: source).hasPrefix("# Field Notes"))
        for body in ["---\nHeading\n---", "---\ntags: [no]\n", "---\ntags: [broken\n---\nBody"] {
            #expect(MarkdownMetadata.body(from: body) == body)
        }
    }

    @Test(arguments: [
        "DROP TABLE document_tags",
        "DROP TABLE document_aliases",
        "ALTER TABLE documents DROP COLUMN excerpt_source_revision",
        "ALTER TABLE link_candidates DROP COLUMN resolved",
        "ALTER TABLE link_candidates DROP COLUMN excerpts",
        "PRAGMA user_version = 0",
        "PRAGMA user_version = 1",
        "PRAGMA user_version = 2",
        "PRAGMA user_version = 3",
        "PRAGMA user_version = 4",
        "PRAGMA user_version = 5",
        "PRAGMA user_version = 6",
        "PRAGMA user_version = 7",
        "PRAGMA user_version = 8",
        "ALTER TABLE documents RENAME COLUMN task TO old_task",
        "PRAGMA user_version = 999"
    ])
    func `incompatible cache requires a complete rebuild across restarts`(_ change: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: notes.path)
        let file = notes.appendingPathComponent("Coast.md")
        let source = Data("# Coast\n#travel".utf8)
        try source.write(to: file)
        let url = root.appendingPathComponent("search.sqlite")
        let initial = try SearchIndex(databaseURL: url)
        _ = try await initial.syncLibrary(library)
        try SearchDatabase(url: url).run(change)
        let interrupted = try SearchIndex(databaseURL: url)
        #expect(interrupted.didRecoverFromCorruption)
        #expect(try await interrupted.documentCount() == 0)
        _ = try await interrupted.syncLibrary(library)
        let resumed = try SearchIndex(databaseURL: url)
        #expect(resumed.didRecoverFromCorruption)
        _ = try await resumed.rebuild(libraries: [library])
        let stable = try SearchIndex(databaseURL: url)
        #expect(!stable.didRecoverFromCorruption)
        #expect(try await stable.syncLibrary(library).unchangedCount == 1)
        #expect(try await stable.tagCounts(in: [library]) == ["travel": 1])
        #expect(try Data(contentsOf: file) == source)
    }

    @Test func `indexed lifecycle`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: notes.path)
        let file = notes.appendingPathComponent("Coast.md")
        let source = "---\r\ntags:\r\n  - Travel/Iceland\r\naliases: Coastline\r\n---\r\n# Light\r\nBlue hour #travel/sea #TRAVEL"
        try Data(source.utf8).write(to: file)
        try Data("Blue hour #travel #archived".utf8).write(to: notes.appendingPathComponent("Old.md"))
        try Data("Blue hour".utf8).write(to: notes.appendingPathComponent("Plain.md"))
        let url = root.appendingPathComponent("search.sqlite")
        let index = try SearchIndex(databaseURL: url)
        _ = try await index.syncLibrary(library)
        let loaded = try DocumentLoader.load(documentID: .init(libraryID: library.id, relativePath: "Coast.md"), in: library)
        #expect(loaded.outline.map(\.title) == ["Light"])
        #expect(loaded.sourceText == source)
        #expect(try Data(contentsOf: file) == Data(source.utf8))
        #expect(try await index.aliases(in: library.id) == ["Coast.md": ["Coastline"]])
        let counts = try await index.tagCounts(in: [library])
        let inventory = try await index.tagDocuments(in: [library, library])
        #expect(inventory.mapValues(\.count) == counts)
        #expect(inventory["travel"]?.map(\.relativePath) == ["Coast.md", "Old.md"])
        #expect(counts == ["travel": 2, "travel/iceland": 1, "travel/sea": 1, "archived": 1])
        #expect(try await index.tagCounts(in: [library], allowedLibraryIDs: []).isEmpty)
        let branches = try await index.searchWithSnippets("tag:travel", in: [library])
        #expect(branches.map(\.evidence) == [[.tags("#travel/iceland  #travel/sea")], [.tags("#travel")]])
        #expect(branches.allSatisfy { $0.snippet.isEmpty })
        let query = #"tag:TRAVEL -tag:archived "blue hou""#
        let matches = try await index.searchWithSnippets(query, in: [library])
        #expect(matches.map(\.result.title) == ["Light"])
        #expect(matches.first?.evidence == [])
        #expect(matches.first?.highlights.isEmpty == false)
        #expect(try await index.search("is:untagged", in: [library]).map(\.relativePath) == ["Plain.md"])
        #expect(try await index.search("tag:travel tag:travel/sea", in: [library]).count == 1)
        #expect(try await index.search("Coastline", in: [library]).isEmpty)
        #expect(try await index.search("tag:travel", in: [library], allowedLibraryIDs: [UUID()]).isEmpty)
        var restricted = library
        restricted.exclusions.append("Old.md")
        #expect(try await index.tagDocuments(in: [restricted])["travel"]?.map(\.relativePath) == ["Coast.md"])
        #expect(try await index.tagCounts(in: [restricted])["travel"] == 1)
        #expect(try await index.search("tag:archived", in: [restricted]).isEmpty)
        #expect(try await index.searchWithSnippets("tag:archived", in: [restricted]).isEmpty)
        var offline = library
        offline.rootPath = root.appendingPathComponent("Offline").path
        #expect(try await index.tagDocuments(in: [offline]).isEmpty)
        #expect(try await index.tagCounts(in: [offline]).isEmpty)
        #expect(try await index.searchWithSnippets("tag:travel", in: [offline]).isEmpty)

        let reopened = try SearchIndex(databaseURL: url)
        #expect(!reopened.didRecoverFromCorruption)
        #expect(try await reopened.syncLibrary(library).unchangedCount == 3)
        #expect(try await reopened.tagCounts(in: [library]) == counts)
        let db = try SearchDatabase(url: url)
        var plan: [String] = []
        let selection = try #require(SearchIndex.selection(.init(requiredTags: ["travel"]), scope: [library.id], limit: 100))
        try db.run("EXPLAIN QUERY PLAN SELECT d.path " + selection.sql, bindings: selection.bindings) {
            plan.append(SearchDatabase.text($0, 3))
        }
        #expect(plan.contains { $0.contains("tags_by_name") })
        try Data("#replacement".utf8).write(to: file)
        _ = try await reopened.syncDocument(relativePath: "Coast.md", in: library)
        #expect(try await reopened.tagDocuments(in: [library])["travel/iceland"] == nil)
        #expect(try await reopened.aliases(in: library.id).isEmpty)
        #expect(try await reopened.tagCounts(in: [library])["travel"] == 1)
        #expect(try await reopened.search("tag:replacement", in: [library]).map(\.relativePath) == ["Coast.md"])
        try FileManager.default.removeItem(at: file)
        _ = try await reopened.syncDocument(relativePath: "Coast.md", in: library)
        #expect(try await reopened.search("tag:replacement", in: [library]).isEmpty)
        _ = try await reopened.rebuild(libraries: [library])
        #expect(try await reopened.tagCounts(in: [library]) == ["travel": 1, "archived": 1])
        try await reopened.removeLibrary(library.id)
        #expect(try await reopened.tagCounts(in: [library]).isEmpty)
    }
}

extension TagSearchTests {
    @Test func `boundaries and offsets`() {
        let raw = "---\r\n# comment 🐦\r\ntags: [null, 'null']\r\naliases: ~\r\n---\r\n## Light"
        let metadata = MarkdownMetadata.extract(from: raw)
        #expect(metadata.tags == ["null"])
        #expect(metadata.aliases.isEmpty)
        let headings = SourceHeadingExtractor.extractMarkdownHeadings(from: raw)
        #expect(headings.map(\.headingPath) == [["Light"]])
        #expect(headings.first?.utf16Range == (raw as NSString).range(of: "## Light"))
        let mixed = "it&#x27;s [[#Setup]] ![[#Embed]] [[Note (x)#Part]] https://example.org/(a)#History\u{2028}more\n#yes (#paren) [#open]"
        #expect(MarkdownMetadata.extract(from: mixed).tags == ["yes", "paren", "open"])
    }

    @Test(.timeLimit(.minutes(1))) func `unsupported YAML aliases`() {
        var source = "---\na0: &a0 [x]\n"
        for i in 1...22 { source += "a\(i): &a\(i) [*a\(i - 1), *a\(i - 1)]\n" }
        source += "? *a22\n: value\n---\nBody"
        #expect(MarkdownMetadata.frontmatterRange(in: source) == nil)
    }

    @Test func `structured filters`() {
        let query = DocumentSearchQuery(parsing: #"tag:#Travel -tag:Old "blue hour" tag:café"#)
        #expect(query.requiredTags == ["Travel", "café"])
        #expect(query.excludedTags == ["Old"])
        #expect(query.text == #""blue hour""#)
        #expect(DocumentSearchQuery(parsing: #""tag:travel""#).requiredTags.isEmpty)
        #expect(DocumentSearchQuery(parsing: "is:untagged").untagged)
    }

    @Test func `excluded note between visible multi-tag notes keeps membership order and counts`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try SearchIndex(databaseURL: root.appendingPathComponent("search.sqlite"))
        var library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        // Insert out of path order, then change exclusions before the index catches up.
        let records = ["C", "A", "B"].map { name in
            var record = SearchRecord(libraryID: library.id, relativePath: name + ".md", revision: "1",
                                      title: name, headings: [], body: "", outboundLinks: [])
            record.metadata = MarkdownMetadata.extract(from: "#trip/\(name) #trip #photo")
            return record
        }
        try await index.upsert(records)
        library.exclusions.append("B.md")
        let inventory = try await index.tagDocuments(in: [library])
        #expect(inventory.mapValues { $0.map(\.relativePath) } == [
            "photo": ["A.md", "C.md"], "trip": ["A.md", "C.md"],
            "trip/a": ["A.md"], "trip/c": ["C.md"]
        ])
        #expect(try await index.tagCounts(in: [library]) == ["photo": 2, "trip": 2, "trip/a": 1, "trip/c": 1])
    }

    @Test func `large scoped inventory`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try SearchIndex(databaseURL: root.appendingPathComponent("search.sqlite"))
        let library = LibraryRecord(displayName: "Drafts", rootPath: root.path)
        let other = UUID()
        let tags = MarkdownMetadata.extract(from: "#work/a #work/b #work")
        let records = (0..<1000).map { i in
            var record = SearchRecord(libraryID: i.isMultiple(of: 2) ? library.id : other,
                                      relativePath: "Draft-\(i).md", revision: "1", title: "Draft",
                                      headings: [], body: "Light study", outboundLinks: [])
            record.metadata = tags
            return record
        }
        try await index.upsert(records)
        let inventory = try await index.tagDocuments(in: [library])
        let expected = Set(stride(from: 0, to: 1000, by: 2).map { DocumentID(libraryID: library.id, relativePath: "Draft-\($0).md") })
        for tag in ["work", "work/a", "work/b"] {
            let documents = inventory[tag] ?? []
            #expect(documents.count == 500)
            #expect(Set(documents) == expected)
        }
        #expect(inventory["work"] == inventory["work/b"])
        #expect(try await index.tagCounts(in: [library]) == ["work": 500, "work/a": 500, "work/b": 500])
        let results = try await index.search(.init(text: "light stu", requiredTags: ["work/a", "work/b"]),
                                             allowedLibraryIDs: [library.id], limit: 17)
        #expect(results.count == 17)
        #expect(results.allSatisfy { $0.libraryID == library.id })
    }

    @Test func `continuations and entities`() {
        for source in [
            "Trip notes\n  see #travel", "Trip notes\n    see #travel",
            "- item\n    over #travel", "> a\n>  b #travel",
            "> quote\nlazy #travel", "- item\nlazy #travel",
            "line\\\nsee #travel", "[foo]: /u\nsee #travel",
            "| A |\n|---|\n| x \\| y #travel |",
            "&#35;num &#x23;hex &num;entity \\#escaped #travel"
        ] {
            #expect(MarkdownMetadata.extract(from: source).tags == ["travel"], "\(source)")
        }
        let nested = "---\na: " + String(repeating: "[", count: 500) + "x" + String(repeating: "]", count: 500) + "\n---"
        #expect(MarkdownMetadata.frontmatterRange(in: nested) == nil)
    }
}

extension TagSearchTests {
    @Test func `properties only notes remain editable`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let source = "---\ntags: [draft]\n---"
        try Data(source.utf8).write(to: root.appendingPathComponent("Template.md"))
        let loaded = try DocumentLoader.load(documentID: .init(libraryID: library.id, relativePath: "Template.md"), in: library)
        #expect(loaded.fallbackReason == nil)
        #expect(loaded.outline.isEmpty)
        #expect(loaded.sourceText == source)
    }
}

extension TagSearchTests {
    @Test func `exclusions before limits`() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try SearchIndex(databaseURL: root.appendingPathComponent("search.sqlite"))
        var library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let tags = MarkdownMetadata.extract(from: "#travel/coast")
        let paths = (0..<200).map { "Archive/\($0).md" } + ["Today.md", "Tomorrow.md"]
        try await index.upsert(paths.map { path in
            var record = SearchRecord(libraryID: library.id, relativePath: path, revision: "1", title: "Tides",
                                      headings: [], body: "Blue hour", outboundLinks: [])
            record.metadata = tags
            return record
        })
        #expect(try await index.search("tag:travel", in: [library], limit: 1).first?.relativePath == "Archive/0.md")
        library.exclusions.append("Archive")
        for query in ["tag:travel", "tag:travel blue hou", "blue hou"] {
            let hits = try await index.search(query, in: [library], limit: 1)
            #expect(hits.map(\.relativePath) == ["Today.md"])
            let rows = try await index.searchWithSnippets(query, in: [library], limit: 1)
            #expect(rows.map(\.result) == hits)
            if query.contains("blue") { #expect(rows.first?.highlights.isEmpty == false) }
            #expect(try await index.search(query, in: [library], limit: 3).map(\.relativePath) == ["Today.md", "Tomorrow.md"])
        }
    }

    @Test func `bounded header scan`() {
        let prefix = "\u{FEFF}---\r\n"
        let properties = "tags: [travel]\r\naliases: [海]\r\n"
        let yaml = properties + String(repeating: "\n", count: 65536 - properties.utf8.count)
        let header = prefix + yaml + "...  \r\n"
        let source = header + "## Shore\r\n"
        #expect(MarkdownMetadata.body(from: source) == "## Shore\r\n")
        #expect(MarkdownMetadata.extract(from: source).aliases == ["海"])
        #expect(SourceHeadingExtractor.extractMarkdownHeadings(from: source).first?.utf16Range.location == header.utf16.count)
        let longLine = String(repeating: "海", count: 400000)
        for malformed in [prefix + yaml, prefix + yaml + "\n---\n", prefix + longLine, "---" + longLine,
                          prefix + yaml + "---" + longLine, prefix + String(repeating: "\n", count: 100000)] {
            #expect(MarkdownMetadata.frontmatterRange(in: malformed) == nil)
        }
    }
}

extension TagSearchTests {
    @Test func `punctuation inside YAML values and comments`() {
        for property in [
            "title: R&D * Lab",
            "title: !foo*bar x",
            "title: !<tag:a*b> x",
            "'@': at\n'&': and",
            "'&': and\n'*': star",
            "'@': at\n'&': and\n'*': star\n'`': tick",
            "title: '&lab'\nsubtitle: \"*lab\"",
            "title: 'Sam''s *lab' # &lab",
            "# &lab and *lab\ntitle: Shore",
            "title: |\n  &lab\n  *lab",
            "title: [\"&lab\", '*lab']"
        ] {
            let header = "---\r\n\(property)\r\ntags: [travel]\r\naliases: [Coast]\r\n---\r\n"
            let source = header + "## Shore\r\n#light"
            let metadata = MarkdownMetadata.extract(from: source)
            #expect(metadata.tags == ["travel", "light"])
            #expect(metadata.aliases == ["Coast"])
            #expect(MarkdownMetadata.body(from: source) == "## Shore\r\n#light")
            #expect(SourceHeadingExtractor.extractMarkdownHeadings(from: source).first?.utf16Range.location == header.utf16.count)
        }
        let source = "---\naliases: [R&D * Lab, '&first', \"*second\"]\n---"
        #expect(MarkdownMetadata.extract(from: source).aliases == ["R&D * Lab", "&first", "*second"])
    }

    @Test func `rejects YAML references before composition`() {
        for property in [
            "title: &lab Research",
            "nested: {'&': and, '*': star}\ntitle: &lab Research\nother: *lab",
            "title: *missing",
            "title: &lab Research\nother: *lab",
            "items: [&lab Research, *lab]",
            "items: {one: &lab [a, b], two: *lab}",
            "title: &lab Research\n? *lab\n: key",
            "title: 'unterminated &lab *lab"
        ] {
            let source = "---\n\(property)\ntags: [travel]\naliases: [Coast]\n---\n## Shore"
            #expect(MarkdownMetadata.frontmatterRange(in: source) == nil)
            #expect(MarkdownMetadata.body(from: source) == source)
            #expect(MarkdownMetadata.extract(from: source).aliases.isEmpty)
        }
    }
}
