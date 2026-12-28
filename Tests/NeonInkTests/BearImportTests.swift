import Foundation
@testable import NeonInkCore
import XCTest

final class BearImportTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private var source: URL { root.appendingPathComponent("Export") }
    private var destination: URL { root.appendingPathComponent("Notes") }

    override func setUpWithError() throws {
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func put(_ path: String, _ text: String) throws {
        let url = source.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func zip() throws -> URL {
        let backup = root.appendingPathComponent("Test.bear2bk")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.currentDirectoryURL = source
        let paths = try fm.subpathsOfDirectory(atPath: source.path).sorted()
        for path in paths {
            let item = source.appendingPathComponent(path)
            if try item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true {
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1609459200)], ofItemAtPath: item.path)
            }
        }
        zip.environment = ["TZ": "UTC"]
        zip.arguments = ["-q9yX", backup.path] + paths
        try zip.run()
        zip.waitUntilExit()
        XCTAssertEqual(zip.terminationStatus, 0)
        return backup
    }

    func testBearThreeTextBundleIdentifiers() throws {
        let ids = ["Map": "11111111-1111-4111-8111-111111111111", "West Pier": "22222222-2222-4222-8222-222222222222"]
        for (title, id) in ids {
            try put("\(title).textbundle/info.json", """
            {"creatorIdentifier":"net.shinyfrog.bear","version":2,"type":"net.daringfireball.markdown",
             "net.shinyfrog.bear":{"bear-note-unique-identifier":"\(id)","version":"2.0"}}
            """)
        }
        let pier = try XCTUnwrap(ids["West Pier"])
        try put("Map.textbundle/text.md", "[route](bear://x-callback-url/open-note?id=\(pier))")
        try put("West Pier.textbundle/text.md", "# West Pier")
        let preview = try BearImport.preview(source: source, destination: destination)
        XCTAssertEqual(preview.notePathsByID, [try XCTUnwrap(ids["Map"]): "Map.md", pier: "West Pier.md"])
        XCTAssertTrue(preview.warnings.isEmpty)
        try preview.commit()
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Map.md"), encoding: .utf8),
                       "[route](West%20Pier.md)")
    }

    func testJoinedCharactersInNoteNames() throws {
        try put("👩‍💻 Work.textbundle/text.md", "Journal")
        try put("می‌خواهم.textbundle/text.md", "Notes")
        let archive = try zip()
        try put("Icon\r", "Finder metadata")
        for input in [source, archive] {
            let plan = try BearImport.preview(source: input, destination: destination)
            XCTAssertEqual(Set(plan.paths), ["👩‍💻 Work.md", "می‌خواهم.md"])
        }
        XCTAssertFalse(BearImport.safe("\u{202E}hidden.md"))
    }

    func testBackup() throws {
        for (name, flag) in [("A", "pinned"), ("B", "pinned"), ("Locked", "encrypted"), ("Old", "archived"), ("Trash", "trashed")] {
            let bundle = "Notes.bear2bk/\(name).textbundle/"
            try put(bundle + "info.json", """
            {"net.shinyfrog.bear":{"uniqueIdentifier":"\(name)","title":"Same","\(flag)":1,
            "creationDate":"2021-01-01T00:00:00Z","modificationDate":"2022-01-01T00:00:00Z"}}
            """)
            try put(bundle + "text.md", "# Heading\n[[Same]] [[Missing]] [B](bear://x-callback-url/open-note?id=B) ![](assets/a%20b.png)")
            try put(bundle + "assets/a b.png", "pixels")
        }
        try put("backup.json", "{}")
        let backup = try zip()
        let original = try Data(contentsOf: backup)
        let plan = try BearImport.preview(source: backup, destination: destination)
        XCTAssertEqual(plan.notes.filter(\.locked).count, 1)
        XCTAssertEqual(plan.notePathsByID, ["A": "A.md", "B": "B.md"])
        XCTAssertEqual(plan.paths, ["A-assets/a b.png", "A.md", "B-assets/a b.png", "B.md"])
        XCTAssertTrue(plan.warnings.contains(.ambiguous("Notes.bear2bk/A.textbundle/text.md", "Same")))
        XCTAssertTrue(plan.warnings.contains(.missing("Notes.bear2bk/A.textbundle/text.md", "Missing")))
        let all = try BearImport.preview(source: backup, destination: destination, includeArchived: true, includeTrashed: true)
        XCTAssertEqual(all.notePathsByID.count, 4)
        XCTAssertFalse(fm.fileExists(atPath: destination.path))
        try plan.commit()
        let a = destination.appendingPathComponent("A.md")
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "# Heading\n[[Same]] [[Missing]] [B](B.md) ![](A-assets/a%20b.png)")
        XCTAssertEqual(try a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, Date(timeIntervalSince1970: 1640995200))
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertThrowsError(try plan.commit())
    }

    func testPreviewUnderSystemAliases() throws {
        try put("Note.md", "Hello")
        for parent in ["/tmp", "/var"] {
            let target = URL(fileURLWithPath: parent, isDirectory: true).appendingPathComponent(UUID().uuidString)
            let plan = try BearImport.preview(source: source, destination: target)
            XCTAssertEqual(plan.paths, ["Note.md"])
            XCTAssertFalse(fm.fileExists(atPath: target.path))
        }
    }

    func testRepeatedTagChangesAreReportedOnceAcrossNotes() throws {
        for path in ["A.md", "B.md"] {
            try put(path, "#meeting notes# #meeting notes# #meeting-notes #meeting-notes #2026#")
        }
        let preview = try BearImport.preview(source: source, destination: destination)
        XCTAssertEqual(preview.warnings, [
            .normalized("#meeting notes#", "#meeting-notes"),
            .collision("meeting notes", "meeting-notes"),
            .normalized("#2026#", "#tag-2026")
        ])
        try preview.commit()
        for path in ["A.md", "B.md"] {
            XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent(path), encoding: .utf8),
                           "#meeting-notes #meeting-notes #meeting-notes #meeting-notes #tag-2026")
        }
    }

    func testExport() throws {
        try put("Folder/A.markdown", "# Heading\n#work/projects #meeting notes# #meeting-notes #2026#\n`#2026#` [[Other]] ![](../img.png)")
        try put("Other.md", "Hi")
        try put("img.png", "image")
        try put("data.json", "ignored")
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertEqual(plan.paths, ["Folder/A.md", "Other.md", "img.png"])
        XCTAssertTrue(plan.warnings.contains(.collision("meeting notes", "meeting-notes")))
        try plan.commit()
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Folder/A.md"), encoding: .utf8),
                       "# Heading\n#work/projects #meeting-notes #meeting-notes #tag-2026\n`#2026#` [Other](../Other.md) ![](../img.png)")
    }

    func testNestedBundlePreservesLeadingCombiningMarksInNoteAndAssetNames() throws {
        let name = "Folder/\u{0301}Trip"
        let asset = "\u{0301}Sky.png"
        try put("Map.md", "# Map")
        try put(name + ".textbundle/text.md", "[[Map]] ![](assets/%CC%81Sky.png)")
        try put(name + ".textbundle/assets/" + asset, "image")

        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertTrue(plan.warnings.isEmpty)
        XCTAssertEqual(Set(plan.paths), ["Map.md", name + ".md", name + "-assets/" + asset])
        try plan.commit()
        let note = try String(contentsOf: destination.appendingPathComponent(name + ".md"), encoding: .utf8)
        XCTAssertEqual(note.removingPercentEncoding, "[Map](../Map.md) ![](\u{0301}Trip-assets/\(asset))")
        let image = destination.appendingPathComponent(name + "-assets/" + asset)
        XCTAssertEqual(try Data(contentsOf: image), Data("image".utf8))
    }

    func testTextBundleBodyIgnoresBackupBesideMarkdown() throws {
        try put("Note.textbundle/text.md", "Keep")
        try put("Note.textbundle/text.backup.md", "Backup")
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertEqual(plan.paths, ["Note.md"])
        try plan.commit()
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note.md"), encoding: .utf8), "Keep")
    }

    func testTextBundleBodyAcceptsMkd() throws {
        try put("Note.textbundle/text.mkd", "Mkd note")
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertEqual(plan.paths, ["Note.md"])
        try plan.commit()
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Note.md"), encoding: .utf8), "Mkd note")
    }

    func testBundleRetryAndCleanupFailure() throws {
        try put("A.textbundle/text.markdown", "Hi")
        let plan = try BearImport.preview(source: source.appendingPathComponent("A.textbundle"), destination: destination)
        XCTAssertThrowsError(try plan.publish {
            let stage = try XCTUnwrap(fm.contentsOfDirectory(atPath: root.path).first { $0.hasPrefix(".bear-") })
            try Data().write(to: root.appendingPathComponent(stage + "/unexpected"))
            throw CancellationError()
        }) { error in
            guard case BearImport.Failure.cleanup = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(fm.fileExists(atPath: destination.path))
        try plan.commit()
        XCTAssertEqual(plan.paths, ["A.md"])
    }

    func testRefuseEscapesAndRacingDestination() throws {
        try put("A.md", "Hi")
        XCTAssertThrowsError(try BearImport.preview(source: source, destination: source.appendingPathComponent("New")))
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertThrowsError(try plan.publish { try Data("mine".utf8).write(to: destination) })
        XCTAssertEqual(try Data(contentsOf: destination), Data("mine".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), ["Export", "Notes"])
        let other = root.appendingPathComponent("Other")
        try put("Note.textbundle/text.md", "Hello")
        let accepted = try zip()
        XCTAssertEqual(try BearImport.preview(source: accepted, destination: other).paths, ["Note.md"])
        try fm.removeItem(at: accepted)

        try fm.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: destination)
        XCTAssertThrowsError(try BearImport.preview(source: source, destination: other))
        let linked = try zip()
        XCTAssertThrowsError(try BearZIP(bytes: Data(contentsOf: linked)).files()) {
            XCTAssertEqual($0 as? BearImport.SourceIssue, .unreadable)
        }
        XCTAssertThrowsError(try BearImport.preview(source: linked, destination: other))
    }

    func testCorruptArchive() throws {
        try put("A.textbundle/text.md", "Hi")
        let data = try Data(contentsOf: zip())
        var traversal = data
        let bundle = Data("A.textbundle/".utf8)
        while let range = traversal.range(of: bundle) {
            traversal.replaceSubrange(range, with: Data("../".utf8) + Data(repeating: 65, count: bundle.count - 3))
        }
        XCTAssertThrowsError(try BearZIP(bytes: traversal).files()) {
            XCTAssertEqual($0 as? BearImport.Failure, .invalidEntry("../AAAAAAAAAA"))
        }
        // The archive lists the folder first. Damage the file's central entry, whose name follows a 46-byte header.
        let file = "A.textbundle/text.md"
        XCTAssertEqual(try BearZIP(bytes: data).files(), [file: Data("Hi".utf8)])
        let central = try XCTUnwrap(data.range(of: Data(file.utf8), options: .backwards)).lowerBound - 46
        XCTAssertEqual(data[central..<central + 4], Data([0x50, 0x4b, 0x01, 0x02]))
        var oversized = data
        oversized[central + 27] = 0x7f
        XCTAssertThrowsError(try BearZIP(bytes: oversized).files()) {
            XCTAssertEqual($0 as? BearImport.SourceIssue, .fileTooLarge(file))
        }
        var corrupt = data
        corrupt[central + 16] ^= 1
        XCTAssertThrowsError(try BearZIP(bytes: corrupt).files()) {
            XCTAssertEqual($0 as? BearImport.SourceIssue, .unreadable)
        }
        XCTAssertThrowsError(try BearZIP(bytes: Data(data.dropLast())).files())
        for name in ["../evil.md", "/evil.md", "a/../../b", "a\\b", "C:/bad"] { XCTAssertFalse(BearImport.safe(name)) }
    }

    func testConflictsAndSnapshot() throws {
        try put("Project.md", "Second")
        try put("Project.markdown", "First")
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertTrue(plan.warnings.contains(.renamed("Project.md", "Project (2).md")))
        try put("Project.md", "Changed")
        try plan.commit()
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("Project (2).md"), encoding: .utf8), "Second")
        XCTAssertThrowsError(try BearImport.preview(source: source, destination: destination))
    }

    func testEmptySelectionAndLimits() throws {
        try put("Locked.textbundle/info.json", #"{"net.shinyfrog.bear":{"encrypted":1}}"#)
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertEqual(plan.paths, [])
        XCTAssertThrowsError(try plan.commit())
        try put("Large.md", "")
        let file = try FileHandle(forWritingTo: source.appendingPathComponent("Large.md"))
        try file.truncate(atOffset: UInt64(BearImport.maxFile) + 1)
        try file.close()
        XCTAssertThrowsError(try BearImport.previewDetailed(source: source, destination: destination)) {
            XCTAssertEqual($0 as? BearImport.SourceIssue, .fileTooLarge("Large.md"))
        }
        XCTAssertThrowsError(try BearImport.preview(source: source, destination: destination)) {
            XCTAssertEqual($0 as? BearImport.Failure, .invalidSource)
        }
    }

    func testParentReplacement() throws {
        try put("Hello.md", "Hi")
        let parent = root.appendingPathComponent("Parent")
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        let plan = try BearImport.preview(source: source, destination: parent.appendingPathComponent("Notes"))
        try fm.moveItem(at: parent, to: destination)
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        XCTAssertThrowsError(try plan.commit())
        try fm.removeItem(at: parent)
        try fm.createSymbolicLink(at: parent, withDestinationURL: destination)
        XCTAssertThrowsError(try plan.commit())
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testPreserveProseAndResolveHeadingsAndAttachments() throws {
        let prose = "Fix #123 it&#39;s color:#123456 #foo#bar\n    ```\n#2026#\n    ````\n"
        try put("A.md", prose + """
        [[B/My Heading]] [[C# notes]] [B](bear://x-callback-url/open-note?title=B&header=Hi)
        ![](img%20(1).png "caption")
        """)
        try put("B.md", "# My Heading")
        try put("C# notes.md", "C")
        try put("img (1).png", "pixels")
        try put(".env tips.md", "hidden")
        try put("unused.png", "image")
        let date = Date(timeIntervalSince1970: 1609459200)
        try fm.setAttributes([.modificationDate: date, .creationDate: date], ofItemAtPath: source.appendingPathComponent("A.md").path)
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertTrue(plan.warnings.contains(.omitted(".env tips.md")))
        XCTAssertTrue(plan.warnings.contains(.omitted("unused.png")))
        XCTAssertTrue(plan.paths.contains("img (1).png"))
        try plan.commit()
        let a = destination.appendingPathComponent("A.md")
        XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), prose + """
        [B/My Heading](B.md#My%20Heading) [C# notes](C%23%20notes.md) [B](B.md#Hi)
        ![](img%20%281%29.png "caption")
        """)
        let values = try a.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        XCTAssertEqual(values.creationDate, date)
        XCTAssertEqual(values.contentModificationDate, date)
    }

    func testLongUnmatchedInputAndBadName() throws {
        try put("A.md", String(repeating: "[a", count: 50000) + "\n#a " + String(repeating: "a ", count: 50000) + "\n[[A]]")
        let plan = try BearImport.preview(source: source, destination: destination)
        try plan.commit()
        XCTAssertTrue(try String(contentsOf: destination.appendingPathComponent("A.md"), encoding: .utf8).hasSuffix("[A](A.md)"))
        try put("Q: why.md", "bad")
        XCTAssertThrowsError(try BearImport.preview(source: source, destination: root.appendingPathComponent("Other"))) {
            XCTAssertEqual($0 as? BearImport.Failure, .invalidEntry("Q: why.md"))
        }
    }

    func testLongImageAndOmissions() throws {
        let literal = "![](data:image/png;base64," + String(repeating: "A", count: 120000) + ")\n```code``` hi\n"
        try put("A.textbundle/text.md", literal + "[[A]]\n<img src=\"assets/a.png\">")
        try put("A.textbundle/assets/a.png", "image")
        try put("A.textbundle/extra.png", "ignored")
        try put("loose.md", "ignored")
        try put("A.textbundle/info.json", #"{"net.shinyfrog.bear":{"archived":null}}"#)
        let plan = try BearImport.preview(source: zip(), destination: destination)
        XCTAssertTrue(plan.warnings.contains(.checkAttachments("A.textbundle/text.md")))
        XCTAssertTrue(plan.warnings.contains(.omitted("A.textbundle/extra.png")))
        XCTAssertTrue(plan.warnings.contains(.omitted("loose.md")))
        try plan.commit()
        XCTAssertTrue(try String(contentsOf: destination.appendingPathComponent("A.md"), encoding: .utf8).hasPrefix(literal + "[A](A.md)"))
    }

    func testIdentifyBadMetadata() throws {
        try put("A.textbundle/info.json", "{")
        XCTAssertThrowsError(try BearImport.preview(source: source, destination: destination)) {
            XCTAssertEqual($0 as? BearImport.Failure, .invalidEntry("A.textbundle/info.json"))
        }
    }

    func testFencesInContainers() throws {
        for (name, opener, prefix) in [("List", "- ", "  "), ("Ordered", "1. ", "   "), ("Quote", "> ", "> ")] {
            let code = opener + "```sh\n" + prefix + "#2026#\n" + prefix + "```\n\n"
            try put(name + ".textbundle/text.md", code + "![](assets/i.png) [[Gone]]")
            try put(name + ".textbundle/assets/i.png", "pixels")
        }
        try put("Unclosed.textbundle/text.md", "```\n![](assets/a.png)")
        let plan = try BearImport.preview(source: source, destination: destination)
        XCTAssertTrue(plan.warnings.contains(.checkAttachments("Unclosed.textbundle/text.md")))
        for name in ["List", "Ordered", "Quote"] {
            let text = try XCTUnwrap(String(data: try XCTUnwrap(plan.payload[name + ".md"]), encoding: .utf8))
            XCTAssertTrue(text.contains("#2026#"))
            XCTAssertTrue(text.contains("![](" + name + "-assets/i.png)"))
            XCTAssertTrue(plan.warnings.contains(.missing(name + ".textbundle/text.md", "Gone")))
        }
    }

    func testNestedListLinks() throws {
        try put("A.textbundle/text.md", "- a\n\t- ![](assets/i.png) [[A]]\n    - ![](assets/i.png) [[A]]\n\n\t![](assets/i.png) [[A]]")
        try put("A.textbundle/assets/i.png", "pixels")
        let plan = try BearImport.preview(source: source, destination: destination)
        let text = try XCTUnwrap(String(data: try XCTUnwrap(plan.payload["A.md"]), encoding: .utf8))
        XCTAssertEqual(text.components(separatedBy: "![](A-assets/i.png) [A](A.md)").count, 4)
    }

    func testPublicPreviewMapsSourceIssuesToInvalidSource() throws {
        XCTAssertThrowsError(try BearImport.preview(source: source, destination: destination)) { error in
            XCTAssertEqual(error as? BearImport.Failure, .invalidSource)
        }
        XCTAssertThrowsError(try BearImport.previewDetailed(source: source, destination: destination)) { error in
            XCTAssertEqual(error as? BearImport.SourceIssue, .emptyExport)
        }
    }
}
