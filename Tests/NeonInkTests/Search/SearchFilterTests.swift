import Foundation
@testable import NeonInkCore
import Synchronization
import Testing

struct SearchFilterTests {
    private func time(_ iso: String, zone: String = "America/Chicago") throws -> SearchTime {
        try SearchTime(now: Date(iso, strategy: .iso8601), calendar: Calendar(identifier: .buddhist),
                       timeZone: #require(TimeZone(identifier: zone)))
    }

    @Test(arguments: ["data:image/png;%ZZ,foo.png", "custom+v1://%ZZ/file.pdf"])
    func `rejects malformed schemes`(_ href: String) {
        var facts = SearchContentFacts()
        facts.inspect(href)
        #expect(!facts.attachment)
    }

    @Test func `attachment classification agrees with pinned reads`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let clock = try time("2026-03-08T18:00:00Z")
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let positives = ["![[Part.STL]]", "[[archive.zip]]", "[file](assets/x:y.pdf)", "[file](file:///tmp/a.pdf)",
                         "[image](./images/frame.png)", "[data](./results.csv)",
                         "[Guide](guide.pdf#section:1)", "[Video](clip.mp4?t=01:23)", "[Photo](12:30.png)",
                         "![Photo](2026-12-26_12:30.png)", "[Slides](talk.odp)", "[Data](data.tsv)",
                         "[Draft](draft.rtfd)", "[Part](part.stp)"]
        let negatives = ["[[2026.12.26]]", "[[v1.2 plan]]", "[Site](example.com)", "[Site](example.app)",
                         "[Site](https://example.com/%ZZ/report.pdf)", "![x](data:image/png;%ZZ,foo.png)",
                         "[Site](custom+v1://%ZZ/file.pdf)", "[file](file://other/tmp/a.pdf)",
                         "[file](file:///tmp/%ZZ/a.pdf)", "  <!-- ![[photo.png]] -->", "[[unknown.xyzzy]]"]
        var expected = Set<String>()
        var all = Set<String>()
        for (i, source) in (positives + negatives).enumerated() {
            let path = "Note-\(i).md"
            try writeUTF8(source, to: path, in: root)
            if i < positives.count { expected.insert(path) }
            all.insert(path)
        }
        _ = try await index.syncLibrary(library)
        for (filter, paths) in [("has:attachment", expected), ("-has:attachment", all.subtracting(expected))] {
            let indexed = try await index.search(filter, in: [library], time: clock)
            let pinned = try MCPReadService.search(query: filter, in: [library], time: clock)
            #expect(Set(indexed.map(\.relativePath)) == paths)
            #expect(Set(pinned.hits.map(\.path)) == paths)
        }
    }

    @Test func `uncapped collection matches scoped snippets`() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, exclusions: ["Hidden"])
        let coordinator = SearchIndexCoordinator(databaseURL: root.appendingPathComponent("index.sqlite"))
        let index = try await coordinator.openIndex().index
        let clock = try time("2026-03-08T18:00:00Z")
        let metadata = MarkdownMetadata.extract(from: "#travel/film")
        let records = (0..<1030).map { i in
            var row = SearchRecord(libraryID: i == 0 ? UUID() : library.id,
                                   relativePath: i == 1 ? "Hidden/Plan.md" : "\(i).md", revision: "v1",
                                   title: "Plan", headings: [], body: "Blue hour", outboundLinks: [])
            row.metadata = metadata
            row.facts = SearchContentFacts(task: "Pack", attachment: true)
            row.modifiedAt = clock.now
            return row
        }
        try await index.upsert(records)
        let query = "tag:travel has:task has:attachment modified:today blue hour"
        let rows = try await coordinator.searchWithSnippets(query, in: [library], limit: .max, time: clock)
        let found = try await coordinator.collectionMatches(query, in: [library], time: clock)
        let matches = try #require(found)
        #expect(matches.count == 1028)
        #expect(matches == Set(rows.map(\.result.documentID)))
        for query in [query, "has:task"] {
            let total = try await coordinator.matchCount(query, in: [library], allowedLibraryIDs: [library.id], time: clock)
            #expect(total == 1028)
        }
        #expect(try await coordinator.matchCount("has:task", in: [library], allowedLibraryIDs: [], time: clock) == 0)
    }

    @Test func `task source lines`() {
        for separator in ["\u{85}", "\u{2028}", "\u{2029}"] {
            for newline in ["\n", "\r", "\r\n"] {
                for task in ["> - [ ] Ship", "- [ ] Ship [x]"] {
                    let source = "one\(separator)two\(newline)\(newline)\(task)"
                    let result = MarkdownRecordExtractor.extract(source: source, fallbackTitle: "") { _ in }
                    #expect(result.facts?.task.hasPrefix("Ship") == true, "Source: \(source)")
                }
            }
        }
    }

    @Test func `invalid dates bind null`() {
        for seconds in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude, Double(Int64.max)] {
            let date = Date(timeIntervalSince1970: seconds)
            #expect(SQLiteBinding.seconds(date) == nil)
            guard case .null = SQLiteBinding.timestamp(date) else { Issue.record("Expected NULL"); continue }
        }
        #expect(SQLiteBinding.seconds(Date(timeIntervalSince1970: -0.1)) == -1)
    }

    @Test func grammar() {
        let query = DocumentSearchQuery(parsing: #"TAG:travel -tag:old Has:TASK -HAS:attachment -MODIFIED:7D "blue hour""#)
        #expect(query.text == #""blue hour""#)
        #expect(query.requiredTags == ["travel"])
        #expect(query.excludedTags == ["old"])
        #expect(query.predicates == [.task(true), .attachment(false), .modified(.lastSevenDays, negated: true)])
        for literal in ["has:", "-has:foo", "modified:", "modified:..", "modified:2026-02-29",
                        "modified:2026-13-40", "modified:2026-12-01..2026-11-01", "modified:20",
                        "modified:2026-01-01...", "tag:one//two", #""has:task""#, #""a modified:today has:task b""#] {
            #expect(DocumentSearchQuery(parsing: literal) == DocumentSearchQuery(text: literal))
        }
    }

    @Test func `checked tasks follow the index rules`() {
        for note in ["- [x] Ship", "> - [x] Ship", "> 1. [X] Ship", "Text\n\n- One\n  - [x] Two", "---\ntags: [film]\n---\n> - [x] Ship"] {
            #expect(MarkdownRecordExtractor.hasCheckedTask(note), "\(note)")
        }
        for note in ["- [ ] Ship", "- [ ] Ship [x]", "> - [ ] Ship", "- Ship [x]", "> - Ship [x]", "- \\[x] Ship", "> - `[x]` Ship", "```\n- [x] Ship\n```", "    - [x] Ship",
                     "---\nnotes:\n  - [x]\n---\nText"] {
            #expect(!MarkdownRecordExtractor.hasCheckedTask(note), "\(note)")
        }
    }

    @Test func `unfinished filters need a choice`() {
        for token in ["has:", "-HAS:ta", "has:attach", "modified:", "-modified:yes", "modified:7", "modified:2026-12", "modified:..",
                      "modified:2026-12-26..2026-12-01", "tag:", "-tag:#", "tag:travel/"] {
            #expect(DocumentSearchQuery.isUnfinishedFilter(token), "\(token)")
            #expect(DocumentSearchQuery.unfinishedFilter(in: "film \(token) tag:sky") == token)
            #expect(DocumentSearchQuery.unfinishedFilter(in: "film \"\(token)\" tag:sky") == nil)
            #expect(DocumentSearchQuery.unfinishedFilter(in: "\"blue \(token) hour\"") == nil)
        }
        for token in ["has:task", "-has:attachment", "has:foo", "modified:7d", "modified:2026-12-01..", "modified:soon", "tag:travel", "tag:/", "tag:travel//", "film"] {
            #expect(!DocumentSearchQuery.isUnfinishedFilter(token), "\(token)")
        }
    }

    @Test func `plain language rules`() throws {
        let locale = Locale(identifier: "en_US")
        func rules(_ query: String, at now: String = "2026-12-26T18:00:00Z") throws -> [String] {
            try DocumentSearchQuery(parsing: query).summary(time: time(now), locale: locale)
        }
        #expect(try rules(#"has:task -has:attachment tag:travel -tag:old is:untagged "has:""#)
            == ["“has:”", "#travel", "Without #old", "Untagged", "Unfinished tasks", "No links to local files"])
        for now in ["2026-12-27T05:59:00Z", "2026-12-27T06:01:00Z"] { #expect(try rules("modified:7d", at: now) == ["Last 7 days"]) }
        #expect(try rules("modified:today -modified:yesterday") == ["Today", "Not yesterday"])
        #expect(try rules("modified:2026-12-26") == ["Dec 26, 2026"])
        #expect(try rules("modified:2026-12-01..") == ["Since Dec 1, 2026"])
        #expect(try rules("modified:..2026-12-26") == ["Through Dec 26, 2026"])
        #expect(try rules("-modified:2026-12-01..") == ["Before Dec 1, 2026"])
        #expect(try rules("-modified:..2026-12-26") == ["After Dec 26, 2026"])
        let range = try #require(rules("modified:2026-12-01..2026-12-26").first)
        #expect(range.hasPrefix("Dec 1") && range.hasSuffix("26, 2026"))
    }

    @Test func `picked days become query text`() throws {
        let clock = try time("2026-12-26T05:30:00Z")
        let first = try time("2026-12-01T18:00:00Z").now
        func value(_ from: Date?, _ through: Date?) -> String? {
            SearchModification.filterValue(from: from, through: through, calendar: clock.calendar)
        }
        // 05:30 GMT is still December 25 in Chicago.
        #expect(value(first, clock.now) == "2026-12-01..2026-12-25")
        #expect(value(first, nil) == "2026-12-01..")
        #expect(value(nil, clock.now) == "..2026-12-25")
        #expect(value(first, first) == "2026-12-01")
        #expect(value(clock.now, first) == nil)
        #expect(value(nil, nil) == nil)
    }

    @Test func `local days`() throws {
        let relative = DocumentSearchQuery(parsing: "-modified:today")
        let absolute = DocumentSearchQuery(parsing: "modified:2026-03-08")
        let spring = try time("2026-03-08T06:00:00Z")
        let fall = try time("2026-11-01T05:00:00Z")
        #expect(relative.dependsOnCurrentDay)
        #expect(!absolute.dependsOnCurrentDay && absolute.hasDateFilter)
        #expect(absolute.nextRefresh(at: spring) == nil)
        #expect(relative.nextRefresh(at: spring)?.timeIntervalSince(spring.now) == 23.0 * 3600.0)
        #expect(relative.nextRefresh(at: fall)?.timeIntervalSince(fall.now) == 25.0 * 3600.0)
        let midnight = try time("2026-03-09T05:00:00Z")
        let tokyo = try time("2026-03-09T04:59:59Z", zone: "Asia/Tokyo")
        let before = try time("2026-03-09T04:59:59Z")
        #expect(SearchModification.today.bounds(before)?.contains(spring.now) == true)
        #expect(SearchModification.today.bounds(midnight)?.contains(spring.now) == false)
        #expect(SearchModification.today.bounds(tokyo)?.contains(spring.now) == false)
        #expect(SearchModification.yesterday.bounds(midnight) == SearchModification.today.bounds(spring))
        let start = try time("2026-03-02T06:00:00Z").now
        #expect(SearchModification.lastSevenDays.bounds(spring) == SearchModification.Bounds(lowerBound: start, upperBound: midnight.now))
        #expect(SearchModification("2026-03-02..2026-03-08")?.bounds(spring) == SearchModification.Bounds(lowerBound: start, upperBound: midnight.now))
        let future = try #require(SearchModification("9999-12-31..")?.bounds(spring))
        #expect(future.lowerBound != nil && future.upperBound == nil)
        #expect(SearchModification("..2026-03-08")?.bounds(spring)?.upperBound == midnight.now)
        #expect(SearchModification("2026-03-02..")?.bounds(spring)?.lowerBound == start)
    }

    @Test func `markdown facts`() {
        func facts(_ source: String) -> SearchContentFacts? {
            MarkdownRecordExtractor.extract(source: MarkdownMetadata.body(from: source), fallbackTitle: "") { _ in }.facts
        }
        for source in ["- [x] done\n- [X] done", "    - [ ] code", "```\n- [ ] code\n```",
                       "<!--\n- [ ] hidden\n-->", "---\ntags:\n  - [ ]\n---\nBody", "`- [ ] example`"] {
            #expect(facts(source)?.task == "", "Source: \(source)")
        }
        for source in ["1. [ ] Ship", "- parent\n  - [ ] Ship", "> - [ ] **Ship**"] {
            #expect(facts(source)?.task == "Ship", "Source: \(source)")
        }
        for source in ["[Guide](file:///tmp/Guide.pdf)", "![[Part.stl]]", "![[Photo.png|300]]", "![photo](../a%20b.jpg)", "[guide](missing.PDF#page=2)", "[[file.zip]]"] {
            #expect(facts(source)?.attachment == true, "Source: \(source)")
        }
        for source in ["[x](#go.pdf)", "[x](//site.com/file.pdf)", "![x](https://example.org/a.png)",
                       "[x](mailto:someone@example.com)", "![x](data:image/png,foo.jpg)", "[[Note]]", "![[A.MD]]",
                       "[x](file.HTML?x=a.pdf)", "`![[Photo.jpg]]`", "<!-- ![[a.png]] -->"] {
            #expect(facts(source)?.attachment == false, "Source: \(source)")
        }
    }

    @Test func `live date change without content edit`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let file = try writeUTF8("- [ ] Print", to: "Plan.md", in: root)
        let clock = try time("2026-03-08T18:00:00Z")
        try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: file.path)
        let scanner = LibrarySnapshotScanner()
        let previous = try await scanner.scanSnapshot(for: library).get()
        let coordinator = SearchIndexCoordinator(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true, snapshot: previous)
        let yesterday = try time("2026-03-07T18:00:00Z")
        try FileManager.default.setAttributes([.modificationDate: yesterday.now], ofItemAtPath: file.path)
        let current = try await scanner.scanSnapshot(for: library).get()
        let diff = LibraryReconciler.reconcile(previous: previous, current: current)
        #expect(!diff.hasChanges)
        #expect(diff.modificationDateChanged.map(\.relativePath) == ["Plan.md"])
        try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: current)
        let rows = try await coordinator.searchWithSnippets("modified:yesterday", in: [library], time: clock)
        #expect(rows.map(\.result.relativePath) == ["Plan.md"])
    }

    @Test func `scoped search and date only updates`() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        var library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let other = LibraryRecord(displayName: "Other", rootPath: workspace.appendingPathComponent("Other").path)
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let clock = try time("2026-03-08T18:00:00Z")
        let text = "#travel/photos blue hour\n\n- [ ] Pack film\n\n![[map.png]]"
        let file = try writeUTF8(text, to: "Plan.md", in: root)
        for target in [file, try writeUTF8(text, to: "Archive/Old.md", in: root),
                       try writeUTF8(text, to: "Plan.md", in: other.rootURL),
                       try writeUTF8("<img src='a.png'>- [ ] task", to: "View.html", in: root)] {
            try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: target.path)
        }
        _ = try await index.rebuild(libraries: [library, other])
        library.exclusions = ["Archive"]
        let query = "tag:travel -tag:old has:task has:attachment modified:today -modified:yesterday"
        let rows = try await index.searchWithSnippets(query, in: [library, other], allowedLibraryIDs: [library.id], limit: 1, time: clock)
        #expect(rows.map(\.evidence) == [[.task("Pack film"), .fileLink, .tags("#travel/photos"), .detail("Modified " + clock.now.formatted(
            Date.FormatStyle(date: .abbreviated, time: .omitted, calendar: clock.calendar, timeZone: clock.calendar.timeZone)
        ))]])
        #expect(rows.first?.evidence.prefix(2).map(\.text) == ["Unfinished task: Pack film", "Links to a local file"])
        // map.png was never created. The evidence names the link, not a file.
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("map.png").path))
        let without = try await index.searchWithSnippets("-has:task -tag:old", in: [library], time: clock)
        #expect(without.map(\.evidence) == [[.detail("Without #old"), .detail("No unfinished tasks")]])
        #expect(try await index.searchWithSnippets("has:task blue hour", in: [library], time: clock).map(\.evidence) == [[]])
        #expect(try await index.search(query + " blue hour", in: [library], time: clock).map(\.relativePath) == ["Plan.md"])
        #expect(try await index.search("is:untagged -has:task has:attachment", in: [library], time: clock).map(\.relativePath) == ["View.html"])
        #expect(try await index.search("modified:2026-03-08.. modified:..2026-03-08", in: [library], time: clock).count == 2)
        #expect(try await index.search("-modified:2026-03-08", in: [library], time: clock).isEmpty)
        #expect(try await index.search("has:task -has:task", in: [library], time: clock).isEmpty)
        let yesterday = try time("2026-03-07T18:00:00Z")
        try FileManager.default.setAttributes([.modificationDate: yesterday.now], ofItemAtPath: file.path)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let reads = Mutex(0)
        await index.observeSyncForTesting { event in
            if case .read = event { reads.withLock { $0 += 1 } }
        }
        let summary = try await index.syncLibrary(library, snapshot: snapshot)
        #expect(summary.unchangedCount == 2)
        if snapshot.documents.values.allSatisfy({ $0.fileVersion?.hasWriteGeneration == true }) {
            #expect(reads.withLock { $0 } == 0)
        }
        #expect(try await index.search(query, in: [library], time: clock).isEmpty)
        #expect(try await index.search("modified:yesterday has:task", in: [library], time: clock).count == 1)
        try FileManager.default.setAttributes([.modificationDate: clock.now], ofItemAtPath: file.path)
        _ = try await index.syncDocument(relativePath: "Plan.md", in: library)
        #expect(try await index.search(query, in: [library], time: clock).count == 1)
        _ = try await index.syncLibrary(library, maxFileBytes: 10)
        for filter in ["has:task", "-has:task", "has:attachment", "-has:attachment"] {
            #expect(try await index.search(filter, in: [library], time: clock).isEmpty)
        }
        #expect(try await index.search("modified:today", in: [library], time: clock).count == 2)
    }
}
