import Darwin
import Foundation
@testable import NeonInkCore
import SQLite3
import Testing

struct SearchIndexTests {
    let a = UUID()
    let b = UUID()
    let path = "notes/O'Brien [100%] 🖋.md"
    let target = "docs/What's_new?.md"

    private func record(_ library: UUID, revision: String = "1", title: String = "Café",
                        links: [String]? = nil) -> SearchRecord {
        SearchRecord(libraryID: library, relativePath: path, revision: revision, title: title,
                     headings: ["Setup", "Migration"], body: "Use \"Swift\" OR SQLite: FTS5*",
                     outboundLinks: links ?? [target, target])
    }

    private func withIndex(_ test: (SearchIndex, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("search.sqlite")
        try await test(SearchIndex(databaseURL: url), url)
    }

    @Test func `scopes duplicate paths and backlinks`() async throws {
        try await withIndex { index, _ in
            try await index.upsert(record(a))
            try await index.upsert(record(b, title: "Private"))
            let all = try await index.search("setup", allowedLibraryIDs: [a, b])
            #expect(Set(all.map(\.libraryID)) == [a, b])
            #expect(all.map(\.relativePath) == [path, path])
            #expect(try await index.search("setup", allowedLibraryIDs: []).isEmpty)
            #expect(try await index.search("private", allowedLibraryIDs: [a]).isEmpty)
            let scoped = try await index.search("setup", allowedLibraryIDs: [a], limit: 1)
            #expect(scoped.map(\.libraryID) == [a])
            #expect(try await index.backlinks(libraryID: a, relativePath: target, allowedLibraryIDs: []) == [])
            #expect(try await index.backlinks(libraryID: b, relativePath: target, allowedLibraryIDs: [a]) == [])
            #expect(try await index.backlinks(libraryID: a, relativePath: target, allowedLibraryIDs: [a, b]) == scoped)
            try await index.removeLibrary(b)
            #expect(try await index.search("setup", allowedLibraryIDs: [a, b]) == scoped)
            #expect(try await index.backlinks(libraryID: b, relativePath: target, allowedLibraryIDs: [b]) == [])
        }
    }

    @Test func `literal queries and indexed fields`() async throws {
        try await withIndex { index, _ in
            try await index.upsert(record(a))
            for query in ["cafe", "Migration", "\"Swift\" OR SQLite: FTS5*", "FTS5"] {
                #expect(try await index.search(query, allowedLibraryIDs: [a]).count == 1)
            }
            for query in ["", "  ", "\"*():", "Swift OR missing", "Swift SQL", "title:Café", "Swift\0missing"] {
                #expect(try await index.search(query, allowedLibraryIDs: [a]).isEmpty)
                #expect(try await index.searchWithSnippets(query, allowedLibraryIDs: [a]).isEmpty)
            }
        }
    }

    @Test func `only the last word in a search phrase matches prefixes`() async throws {
        try await withIndex { index, _ in
            try await index.upsert([record(a, title: "Kilo Server"), record(b, title: "KiloClaw Server")])

            let results = try await index.search("kil", allowedLibraryIDs: [a, b])
            #expect(Set(results.map(\.libraryID)) == [a, b])
            let snippets = try await index.searchWithSnippets(" KIL ", allowedLibraryIDs: [a, b])
            #expect(snippets.map(\.result) == results)
            let scoped = try await index.searchWithSnippets("kilo", allowedLibraryIDs: [b])
            #expect(scoped.map(\.result.libraryID) == [b])

            let phrase = try await index.search("kilo ser", allowedLibraryIDs: [a, b])
            #expect(phrase.map(\.libraryID) == [a])
            for query in ["ilo", "kil ser", "server kilo", "kil* OR missing"] {
                #expect(try await index.searchWithSnippets(query, allowedLibraryIDs: [a, b]).isEmpty)
            }
        }
    }

    @Test func `prefix matches keep the full heading and body highlight`() async throws {
        try await withIndex { index, _ in
            try await index.upsert(record(a))
            let headings = try await index.searchWithSnippets("mig", allowedLibraryIDs: [a])
            #expect(headings.first?.matchedHeading == "Migration")
            #expect(headings.first?.matchedHeadingSlug == "migration")

            let body = try await index.searchWithSnippets("swi", allowedLibraryIDs: [a])
            let hit = try #require(body.first)
            let word = (hit.snippet as NSString).range(of: "Swift")
            #expect(hit.highlights == [.init(location: word.location, length: word.length)])
        }
    }

    @Test func `private use characters remain searchable beside heading boundaries`() async throws {
        try await withIndex { index, _ in
            let mark = "\u{E000}"
            let title = "Icon " + mark
            let heading = "Section " + mark + mark
            let body = mark + " text " + mark + mark + " end"
            try await index.upsert(SearchRecord(libraryID: a, relativePath: path, revision: "1", title: title,
                                                headings: ["Intro", heading], body: body, outboundLinks: []))
            try await index.upsert(record(b))
            let hits = try await index.searchWithSnippets(mark, allowedLibraryIDs: [a, b])
            #expect(hits.map(\.result.libraryID) == [a])
            let hit = try #require(hits.first)
            #expect(hit.result.title == title)
            #expect(hit.matchedHeading == heading)
            #expect(hit.snippet == body)
            #expect(hit.highlights == [.init(location: 0, length: 1), .init(location: 7, length: 2)])
            for phrase in [title, heading, body] {
                #expect(try await index.search(phrase, allowedLibraryIDs: [a, b]).map(\.libraryID) == [a])
            }
        }
    }

    @Test func `literal separators are source text and only real matches are highlighted`() async throws {
        try await withIndex { index, _ in
            let body = "Start 🖋 \u{1E}Other\u{1F} needle"
            for heading in ["\u{1E}Other", "\u{1E}Other\u{1F}"] {
                try await index.upsert(SearchRecord(libraryID: a, relativePath: path, revision: "1", title: "Title",
                                                    headings: [heading], body: body, outboundLinks: []))
                let hits = try await index.searchWithSnippets("needle", allowedLibraryIDs: [a])
                let hit = try #require(hits.first)
                #expect(hit.matchedHeading == nil)
                #expect(hit.matchedHeadingSlug == nil)
                #expect(hit.snippet == body)
                let range = (body as NSString).range(of: "needle")
                #expect(hit.highlights == [.init(location: range.location, length: range.length)])
            }
        }
    }

    @Test func `replaces terms and links then deletes`() async throws {
        try await withIndex { index, url in
            try await index.upsert(record(a))
            try await index.upsert(SearchRecord(libraryID: a, relativePath: path, revision: "2",
                                                title: "Updated", headings: [], body: "", outboundLinks: ["new.md"]))
            let reopened = try SearchIndex(databaseURL: url)
            for old in ["Café", "Setup", "SQLite"] {
                #expect(try await reopened.search(old, allowedLibraryIDs: [a]).isEmpty)
            }
            let hits = try await reopened.search("updated", allowedLibraryIDs: [a])
            #expect(hits.map(\.revision) == ["2"])
            #expect(try await reopened.backlinks(libraryID: a, relativePath: target, allowedLibraryIDs: [a]) == [])
            #expect(try await reopened.backlinks(libraryID: a, relativePath: "new.md", allowedLibraryIDs: [a]) == hits)
            try await reopened.delete(libraryID: a, relativePath: path)
            #expect(try await index.search("updated", allowedLibraryIDs: [a]).isEmpty)
            #expect(try await index.backlinks(libraryID: a, relativePath: "new.md", allowedLibraryIDs: [a]) == [])
        }
    }

    @Test func `rebuild restores and replaces all libraries`() async throws {
        try await withIndex { index, url in
            let records = [record(a), record(b)]
            try await index.rebuild(records)
            let expected = try await index.search("setup", allowedLibraryIDs: [a, b])
            let fresh = try SearchIndex(databaseURL: url.deletingLastPathComponent().appendingPathComponent("fresh.db"))
            try await fresh.rebuild(records)
            #expect(expected.count == 2)
            #expect(Set(expected.map(\.documentID)) == [
                DocumentID(libraryID: a, relativePath: path), DocumentID(libraryID: b, relativePath: path)
            ])
            #expect(try await fresh.search("setup", allowedLibraryIDs: [a, b]) == expected)
            for library in [a, b] {
                let links = try await fresh.backlinks(libraryID: library, relativePath: target, allowedLibraryIDs: [library])
                #expect(links.map(\.documentID) == [DocumentID(libraryID: library, relativePath: path)])
            }
            try await fresh.rebuild([])
            #expect(try await fresh.search("setup", allowedLibraryIDs: [a, b]).isEmpty)
            #expect(try await fresh.backlinks(libraryID: a, relativePath: target, allowedLibraryIDs: [a]) == [])
        }
    }

    @Test func `failed writes restore previous terms and links`() async throws {
        try await withIndex { index, url in
            try await index.upsert(record(a))
            var connection: OpaquePointer?
            try #require(sqlite3_open(url.path, &connection) == SQLITE_OK)
            defer { sqlite3_close(connection) }
            let trigger = """
            CREATE TRIGGER fail_link BEFORE INSERT ON links WHEN new.target = 'fail'
            BEGIN SELECT RAISE(ABORT, 'test failure'); END
            """
            try #require(sqlite3_exec(connection, trigger, nil, nil, nil) == SQLITE_OK)
            let invalid = record(a, revision: "2", title: "Replacement", links: ["fail"])
            await #expect(throws: SearchDatabaseError.self) { try await index.upsert(invalid) }
            await #expect(throws: SearchDatabaseError.self) { try await index.rebuild([record(b), invalid]) }
            let restored = try await index.search("setup", allowedLibraryIDs: [a, b])
            #expect(restored.map(\.revision) == ["1"])
            #expect(try await index.search("replacement", allowedLibraryIDs: [a]).isEmpty)
            #expect(try await index.backlinks(libraryID: a, relativePath: target, allowedLibraryIDs: [a]) == restored)
        }
    }

    @Test func `ranks title above heading above body`() async throws {
        try await withIndex { index, _ in
            // Path order is the reverse of the expected ranking, and each note has
            // three words with one hit, so only the column weights can decide.
            func note(_ path: String, title: String, heading: String, body: String) -> SearchRecord {
                SearchRecord(libraryID: a, relativePath: path, revision: "1", title: title,
                             headings: [heading], body: body, outboundLinks: [])
            }
            try await index.upsert([
                note("a-body.md", title: "Release", heading: "Checklist", body: "Rollback"),
                note("m-heading.md", title: "Release", heading: "Rollback", body: "Checklist"),
                note("z-title.md", title: "Rollback", heading: "Release", body: "Checklist")
            ])
            let results = try await index.search("rollback", allowedLibraryIDs: [a])
            #expect(results.map(\.relativePath) == ["z-title.md", "m-heading.md", "a-body.md"])
        }
    }

    @Test func `replace library and prune libraries maintain isolation`() async throws {
        try await withIndex { index, _ in
            let c = UUID()
            try await index.upsert([
                record(a, title: "Alpha"),
                record(b, title: "Beta"),
                record(c, title: "Gamma")
            ])

            let aReplacement = SearchRecord(
                libraryID: a,
                relativePath: "fresh.md",
                revision: "3",
                title: "Fresh Alpha",
                headings: [],
                body: "Replacement content",
                outboundLinks: ["docs/new.md"]
            )
            try await index.replaceLibrary(a, records: [aReplacement])

            #expect(try await index.documentCount(for: a) == 1)
            #expect(try await index.documentCount(for: b) == 1)
            #expect(try await index.documentCount(for: c) == 1)
            #expect(try await index.indexedRevision(libraryID: a, relativePath: path) == nil)
            #expect(try await index.indexedRevision(libraryID: a, relativePath: "fresh.md") == "3")
            #expect(try await index.search("beta", allowedLibraryIDs: [a, b, c]).map(\.libraryID) == [b])

            try await index.pruneLibraries(keeping: [a, c])
            #expect(try await index.indexedLibraryIDs() == [a, c])
            #expect(try await index.search("beta", allowedLibraryIDs: [a, b, c]).isEmpty)
            #expect(try await index.integrityCheck())
        }
    }

    @Test func `missing full text fails integrity and requests recovery on reopen`() async throws {
        try await withIndex { index, url in
            try await index.upsert(record(a))
            try SearchDatabase(url: url).run("DELETE FROM content_fts")
            #expect(try await index.documentCount() == 1)
            #expect(try await index.search("setup", allowedLibraryIDs: [a]).isEmpty)
            #expect(try await index.integrityCheck() == false)
            let reopened = try SearchIndex(databaseURL: url)
            #expect(reopened.didRecoverFromCorruption)
            try await reopened.rebuild([record(a)])
            #expect(try await reopened.search("setup", allowedLibraryIDs: [a]).count == 1)
            #expect(try await reopened.integrityCheck())
        }
    }

    @Test func `equal counts with shifted full text IDs require recovery on reopen`() async throws {
        try await withIndex { index, url in
            try await index.upsert(record(a))
            try SearchDatabase(url: url).run("UPDATE content_fts SET rowid = rowid + 10")
            let reopened = try SearchIndex(databaseURL: url)
            #expect(reopened.didRecoverFromCorruption)
            #expect(try await reopened.documentCount() == 0)
        }
    }

    @Test func `explicit integrity compares row IDs and rebuild removes orphaned full text`() async throws {
        try await withIndex { index, url in
            try await index.upsert(record(a))
            try SearchDatabase(url: url).run("UPDATE content_fts SET rowid = rowid + 10")
            #expect(try await index.integrityCheck() == false)
            try await index.rebuild([record(a)])
            #expect(try await index.integrityCheck())
            #expect(try await index.search("setup", allowedLibraryIDs: [a]).count == 1)
            try SearchDatabase(url: url).run("UPDATE content_fts SET rowid = rowid + 10")
            try await index.reset()
            #expect(try await index.integrityCheck())
        }
    }

    @Test func `recovers from corrupt database file and creates missing parent directory`() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }

        let nestedDBURL = workspace
            .appendingPathComponent("cache", isDirectory: true)
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent("search.sqlite", isDirectory: false)

        let initial = try SearchIndex(databaseURL: nestedDBURL)
        #expect(initial.didRecoverFromCorruption == false)
        try await initial.upsert(record(a))
        #expect(try await initial.documentCount() == 1)

        try Data("this is not a valid sqlite database file at all!".utf8).write(to: nestedDBURL, options: .atomic)

        let recovered = try SearchIndex(databaseURL: nestedDBURL)
        #expect(recovered.didRecoverFromCorruption == true)
        #expect(try await recovered.documentCount() == 0)
        #expect(try await recovered.integrityCheck() == true)

        try await recovered.rebuild([record(a)])
        #expect(try !SearchIndex(databaseURL: nestedDBURL).didRecoverFromCorruption)
        #expect(try await recovered.search("setup", allowedLibraryIDs: [a]).count == 1)
        #expect(try await recovered.backlinks(libraryID: a, relativePath: target, allowedLibraryIDs: [a]).count == 1)

        // Calling deleteDatabase on a nonexistent path is idempotent.
        let nonexistent = workspace.appendingPathComponent("never-created.sqlite")
        try SearchIndex.deleteDatabase(at: nonexistent)

        // Opening a directory path as databaseURL must throw and never delete the directory.
        let dirPath = workspace.appendingPathComponent("not-a-file", isDirectory: true)
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        #expect(throws: SearchDatabaseError.self) {
            _ = try SearchIndex(databaseURL: dirPath)
        }
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: dirPath.path, isDirectory: &isDir) && isDir.boolValue)
    }

    @Test func `recovery does not overwrite a symlink or unrelated marker`() async throws {
        try await withIndex { _, url in
            let marker = url.appendingPathExtension("rebuilding")
            let target = url.deletingLastPathComponent().appendingPathComponent("notes.md")
            let notes = Data("Unrelated notes".utf8)
            try notes.write(to: target)
            let damage = Data(repeating: 0x3C, count: 4096)
            try damage.write(to: url, options: .atomic)
            try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: target)
            #expect(throws: (any Error).self) { _ = try SearchIndex(databaseURL: url) }
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: marker.path) == target.path)
            #expect(try Data(contentsOf: target) == notes)
            try FileManager.default.removeItem(at: marker)
            try notes.write(to: marker)
            #expect(throws: (any Error).self) { _ = try SearchIndex(databaseURL: url) }
            #expect(try Data(contentsOf: marker) == notes)
            #expect(try Data(contentsOf: url) == damage)
        }
    }

    @Test func `a contending opener reads the marker published before the lock is released`() async throws {
        try await withIndex { _, url in
            let marker = url.appendingPathExtension("rebuilding")
            let replacement = UUID()
            let observed = try await Task.detached {
                var lock = Darwin.open(marker.appendingPathExtension("lock").path, O_RDWR | O_EXLOCK | O_NONBLOCK)
                try #require(lock >= 0)
                defer { if lock >= 0 { Darwin.close(lock) } }
                var elapsed: UInt32 = 0
                return try SearchDatabase.withRecoveryLock(at: url, waitForRetry: { delay in
                    // Simulate a flush longer than the original 25 ms budget.
                    elapsed += delay
                    guard elapsed >= 50_000 else { return }
                    try Data(replacement.uuidString.utf8).write(to: marker, options: .atomic)
                    Darwin.close(lock)
                    lock = -1
                }) { directory, marker in
                    try SearchDatabase.recoveryID(in: directory, marker: marker)
                }
            }.value
            #expect(observed == replacement)
        }
    }

    @Test(arguments: [false, true])
    func `an opener joins a concurrent recovery without replacing its marker`(damaged: Bool) async throws {
        try await withIndex { _, url in
            if damaged { try SearchDatabase(url: url).run("PRAGMA user_version = 8") }
            let marker = url.appendingPathExtension("rebuilding")
            var winner: SearchIndex?
            var published: Data?
            let joined = try SearchIndex(databaseURL: url, beforeVerification: {
                winner = try SearchIndex.recreate(databaseURL: url)
                published = try Data(contentsOf: marker)
            })
            let replacement = try #require(winner)
            #expect(joined.databaseIdentity == replacement.databaseIdentity)
            #expect(joined.didRecoverFromCorruption)
            #expect(try Data(contentsOf: marker) == published)
            try await joined.rebuild([record(a)])
            #expect(try await replacement.search("setup", allowedLibraryIDs: [a]).count == 1)
            #expect(try !SearchIndex(databaseURL: url).didRecoverFromCorruption)
        }
    }

    @Test func `cancellation stops a contending recovery before it acquires the lock`() async throws {
        try await withIndex { _, url in
            let path = url.appendingPathExtension("rebuilding.lock").path
            let lock = Darwin.open(path, O_RDWR | O_EXLOCK | O_NONBLOCK)
            try #require(lock >= 0)
            defer { Darwin.close(lock) }
            let waiter = Task<Void, Error> {
                try SearchDatabase.withRecoveryLock(at: url, waitForRetry: { _ in
                    withUnsafeCurrentTask { $0?.cancel() }
                }) { _, _ in _ = Issue.record("Cancelled opener acquired the lock") }
            }
            await #expect(throws: CancellationError.self) { try await waiter.value }
        }
    }

    @Test func `recovery publication and completion respect the same writer lock`() async throws {
        try await withIndex { _, url in
            let older = try SearchIndex.recreate(databaseURL: url)
            let marker = url.appendingPathExtension("rebuilding")
            let original = try Data(contentsOf: marker)
            do {
                let lock = Darwin.open(marker.appendingPathExtension("lock").path, O_RDWR | O_EXLOCK | O_NONBLOCK)
                try #require(lock >= 0)
                defer { Darwin.close(lock) }
                #expect(throws: POSIXError(.EAGAIN)) { _ = try SearchIndex(databaseURL: url) }
                await #expect(throws: POSIXError(.EAGAIN)) { try await older.rebuild([]) }
                #expect(throws: POSIXError.self) { try SearchDatabase.discardCorruptDatabase(at: url, expecting: older.databaseIdentity) }
                #expect(try Data(contentsOf: marker) == original)
            }
            let newer = try SearchIndex.recreate(databaseURL: url)
            let replacement = try Data(contentsOf: marker)
            #expect(replacement != original)
            let oldID = try #require(UUID(uuidString: String(decoding: original, as: UTF8.self)))
            #expect(throws: POSIXError(.ESTALE)) {
                try SearchDatabase.completeRecovery(at: url, expecting: newer.databaseIdentity, id: oldID)
            }
            let currentID = try #require(UUID(uuidString: String(decoding: replacement, as: UTF8.self)))
            #expect(throws: POSIXError(.ESTALE)) {
                try SearchDatabase.completeRecovery(at: url, expecting: older.databaseIdentity, id: currentID)
            }
            #expect(throws: POSIXError(.ESTALE)) {
                try SearchDatabase.discardCorruptDatabase(at: url, expecting: older.databaseIdentity)
            }
            #expect(LibraryFileSystem.fileIdentity(of: url) == newer.databaseIdentity)
            #expect(try Data(contentsOf: marker) == replacement)
            try await newer.rebuild([])
            #expect(try !SearchIndex(databaseURL: url).didRecoverFromCorruption)
        }
    }

    @Test func `an older rebuild cannot clear a later recovery request`() async throws {
        try await withIndex { _, url in
            let older = try SearchIndex.recreate(databaseURL: url)
            let marker = url.appendingPathExtension("rebuilding")
            let replacement = Data(UUID().uuidString.utf8)
            try replacement.write(to: marker, options: .atomic)
            await #expect(throws: POSIXError.self) { try await older.rebuild([]) }
            #expect(try Data(contentsOf: marker) == replacement)
            let current = try SearchIndex(databaseURL: url)
            #expect(current.didRecoverFromCorruption)
            try await current.rebuild([])
            #expect(try !SearchIndex(databaseURL: url).didRecoverFromCorruption)
        }
    }
}
