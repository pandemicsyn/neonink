@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class TagRenameTests: XCTestCase, BoolWaitUntilTestSupport {
    typealias Fixture = LinkImpactTests.Fixture
    let rename = TagRename(from: "travel", to: "trips")!

    private func check(_ input: String, _ expected: String, from: String = "travel", to: String = "trips") throws {
        let operation = try XCTUnwrap(TagRename(from: from, to: to))
        let result = try operation.rewrite(input, metadata: .extract(from: input))
        let data = Data(expected.utf8)
        // A change with the same bytes would still list the note and save it.
        guard data != Data(input.utf8) else { return XCTAssertNil(result, input) }
        XCTAssertEqual(try XCTUnwrap(result, input).data, data, input)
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

    func testRenameExplainsDestinationLimits() {
        XCTAssertTrue(TagRenamePresentation.nameHint("2026")?.contains("letter, hyphen or underscore") == true)
        XCTAssertNil(TagRenamePresentation.nameHint("2026/travel"))
        XCTAssertNotNil(TagRename(from: "travel", to: "2026/travel"))
        let levels = Array(repeating: "a", count: 16).joined(separator: "/")
        XCTAssertNil(TagRenamePresentation.nameHint(levels))
        XCTAssertTrue(TagRenamePresentation.nameHint(levels + "/a")?.contains("16 levels") == true)
        let limit = String(repeating: "a", count: 256)
        XCTAssertNil(TagRenamePresentation.nameHint(limit))
        XCTAssertTrue(TagRenamePresentation.nameHint(limit + "a")?.contains("256 UTF-8 bytes") == true)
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

    private func pairs(_ text: String, _ operation: TagRename? = nil) throws -> [TagRename.LinePair] {
        try XCTUnwrap((operation ?? rename).rewrite(text, metadata: .extract(from: text), hidesComments: true)).edits
    }

    func testHiddenCommentChanges() throws {
        for (input, count, hidden) in [
            ("#travel %% #travel #travel/japan %% #travel", 4, 2),
            ("---\ntags: [travel]\n---\n%%\r\n🦊 #travel\r\n%%\r\n#travel", 3, 1),
            ("`%%` #travel `%%`", 1, 0),
            ("\\%% #travel", 1, 0),
            ("100%% sure #travel", 1, 0),
            ("```\n%%\n```\n#travel\n```\n%%\n```", 1, 0),
            ("https://a/%%1 #travel https://b/%%2", 1, 0),
            ("%% `#travel` [#travel](#travel) %% #travel", 1, 0),
            ("\u{feff}%% #travel %% #travel", 2, 1),
            ("%% note %% #travel", 1, 0),
            ("%%\n#travel", 1, 0)
        ] {
            let metadata = MarkdownMetadata.extract(from: input)
            let vault = try XCTUnwrap(rename.rewrite(input, metadata: metadata, hidesComments: true))
            let plain = try XCTUnwrap(rename.rewrite(input, metadata: metadata))
            XCTAssertEqual(vault.count, count, input)
            XCTAssertEqual(vault.edits.count, count, input)
            XCTAssertEqual(vault.hiddenCount, hidden, input)
            XCTAssertEqual(vault.edits.count(where: \.hidden), hidden, input)
            // Detection only explains the change. It never alters what's written.
            XCTAssertEqual(vault.data, plain.data, input)
            XCTAssertEqual(plain.hiddenCount, 0, input)
            XCTAssertEqual(vault.edits.map(\.before), plain.edits.map(\.before), input)
        }
        // With too many edits to show, the ones Read hides come first.
        let many = String(repeating: "#travel ", count: 150) + (1...30).map { "\n%% note \($0) #travel %%" }.joined()
        let change = try XCTUnwrap(rename.rewrite(many, metadata: .extract(from: many), hidesComments: true))
        XCTAssertEqual(change.count, 180)
        XCTAssertEqual(change.hiddenCount, 30)
        XCTAssertEqual(change.edits.count, 100)
        XCTAssertEqual(change.edits.count(where: \.hidden), 30)
        XCTAssertEqual(change.edits.last?.after?.text, "%% note 30 #trips %%")
    }

    func testEveryEditShowsItsOwnLine() throws {
        let trip = try XCTUnwrap(TagRename(from: "trip", to: "journey"))
        let shore = "Roll of film. #trip\n\n%%\n- [ ] Check the old light meter. #trip\n- [ ] Find the missing color chart. #trip/north\n%%\n\nShow the syntax as `#trip` inside code.\n"
        let edits = try pairs(shore, trip)
        XCTAssertEqual(edits.map(\.before.text), ["Roll of film. #trip", "- [ ] Check the old light meter. #trip", "- [ ] Find the missing color chart. #trip/north"])
        XCTAssertEqual(edits.map(\.after?.text), ["Roll of film. #journey", "- [ ] Check the old light meter. #journey", "- [ ] Find the missing color chart. #journey/north"])
        XCTAssertEqual(edits.map(\.before.changed), ["#trip", "#trip", "#trip/north"])
        XCTAssertEqual(edits.map(\.after?.changed), ["#journey", "#journey", "#journey/north"])
        XCTAssertEqual(edits.map(\.hidden), [false, true, true])
        // Two edits can share a line. Both rows show the real result.
        let shared = try pairs("#trip and #trip/north", trip)
        XCTAssertEqual(shared.map(\.after?.text), ["#journey and #journey/north", "#journey and #journey/north"])
        XCTAssertEqual(shared.map(\.after?.changed), ["#journey", "#journey/north"])
    }

    func testMergePairsShowOneTag() throws {
        let merge = try XCTUnwrap(TagRename(from: "journey", to: "travel"))
        for (tags, after) in [("[journey, travel]", "[travel]"), ("[travel, journey]", "[travel]"), ("[a, journey, travel]", "[a, travel]"), ("journey", "travel")] {
            let edits = try pairs("---\ntags: \(tags)\n---\nBody", merge)
            XCTAssertEqual(edits.map(\.before.text), ["tags: \(tags)"])
            XCTAssertEqual(edits.map(\.after?.text), ["tags: \(after)"])
        }
        // Removals can touch each other. Every row shows the finished line.
        for (tags, changed, after) in [("[journey, journey, travel]", ["journey, ", "journey, "], "[travel]"),
                                       // The writer keeps a tag it can't cut cleanly, and the preview says so.
                                       ("[travel, journey, journey]", ["journey, ", "journey"], "[travel, travel]")] {
            let edits = try pairs("---\ntags: \(tags)\n---\n", merge)
            XCTAssertEqual(edits.map(\.before.changed), changed, tags)
            XCTAssertEqual(edits.map(\.after?.text), ["tags: \(after)", "tags: \(after)"], tags)
        }
        for newline in ["\n", "\r\n", "\r"] {
            let edits = try pairs(["---", "tags:", "  - journey", "  - 海", "  - journey", "  - travel", "---", "#journey"].joined(separator: newline), merge)
            XCTAssertEqual(edits.map(\.before.text), ["- journey", "- journey", "#journey"])
            XCTAssertEqual(edits.map(\.after?.text), [nil, nil, "#travel"])
        }
    }

    func testLongLinesAreCutAtTheSameWords() throws {
        let words = "Load a fresh roll of film "
        for shift in 0..<30 {
            let text = "Above\n" + String(repeating: words, count: 5) + words.prefix(shift) + " #travel " + String(repeating: words, count: 20) + "\nBelow"
            let edit = try XCTUnwrap(pairs(text).first)
            let before = edit.before.text
            XCTAssertTrue(before.hasPrefix("…") && before.hasSuffix("…"), before)
            XCTAssertEqual(before.replacingOccurrences(of: "#travel", with: "#trips"), edit.after?.text)
            let shown = before.dropFirst().dropLast()
            let place = try XCTUnwrap(text.range(of: shown))
            XCTAssertTrue(text[..<place.lowerBound].last?.isWhitespace == true && text[place.upperBound...].first?.isWhitespace == true, before)
            XCTAssertFalse(shown.first?.isWhitespace == true || shown.last?.isWhitespace == true, before)
        }
        // Keep a neighboring tag whole wherever the cut falls.
        for gap in 0..<130 {
            let space = String(String(repeating: "of film ", count: 20).prefix(gap)) + " "
            let text = String(repeating: words, count: 5) + "#travel " + space + "#travel " + space + "#travel " + String(repeating: words, count: 8)
            let edits = try pairs(text)
            XCTAssertEqual(edits.count, 3)
            for edit in edits {
                let before = edit.before.text
                XCTAssertEqual(before.replacingOccurrences(of: "#travel", with: "#trips"), edit.after?.text)
                XCTAssertFalse(before.replacingOccurrences(of: "#travel ", with: "").replacingOccurrences(of: "#travel…", with: "").contains("#"), before)
            }
        }
        // Nothing on the line is left out here, so there's nothing to mark.
        for text in ["#travel", "Above\nBefore #travel after  \n\nBelow", "%% #travel %%"] {
            let edits = try pairs(text)
            XCTAssertEqual(edits.count, 1, text)
            XCTAssertFalse(edits.contains { ($0.before.text + ($0.after?.text ?? "")).contains("…") }, text)
        }
        // Without a space to cut at, keep the text instead of dropping it all.
        let solid = try XCTUnwrap(pairs(String(repeating: "旅", count: 100) + " #travel " + String(repeating: "海", count: 200)).first)
        XCTAssertEqual(solid.before.text, "…" + String(repeating: "旅", count: 48) + " #travel " + String(repeating: "海", count: 79) + "…")
    }

    func testPairsAllowNeighboringPropertyEdits() throws {
        let merge = try XCTUnwrap(TagRename(from: "a", to: "b"))
        let long = "very-long-subtag-name-that-is-over-sixty-bytes-long-1234567890"
        // Merging removes whole list lines, which can touch each other.
        for (lines, removed) in [
            ("  - b/\(long)\n  - b\n  - a/\(long)\n  - a\n", ["- a/\(long)", "- a"]), ("  - a\n  - a\n  - b\n", ["- a", "- a"]),
            ("  - b\r\n  - a\r\n  - a\r\n", ["- a", "- a"]), ("  - 海\n  - b\n  - a\n", ["- a"])
        ] {
            for shift in 0..<40 {
                let body = String(repeating: "x", count: 30 + shift) + " %% #a %% end"
                let edits = try pairs("---\ntags:\n\(lines)---\n" + body, merge)
                let last = try XCTUnwrap(edits.last)
                XCTAssertEqual(edits.dropLast().map(\.before.text), removed, lines)
                XCTAssertTrue(edits.dropLast().allSatisfy { $0.after == nil }, lines)
                XCTAssertTrue(last.hidden && last.before.text.hasSuffix(" %% #a %% end") && last.after?.text.hasSuffix(" %% #b %% end") == true, lines)
            }
        }
        for tags in ["[\"\u{3000}a\"]", "[b, 海, a]"] {
            let edits = try pairs("---\ntags: \(tags)\n---\nEnd #a", merge)
            XCTAssertEqual(edits.count, 2, tags)
            for edit in edits {
                XCTAssertFalse((edit.before.text + (edit.after?.text ?? "")).contains("\u{fffd}"), tags)
            }
        }
    }

    private func sheetHeights(_ store: AppStore, _ plan: TagRenamePreview, tag: String = "travel", error: String? = nil, result: TagRenameResult? = nil)
        -> (least: CGFloat, ideal: CGFloat) {
        let sheet = TagRenameSheet(store: store, tag: tag, scope: plan.library.id, name: "trips", preview: plan, selected: plan.rows.first?.id, error: error, result: result)
        let host = NSHostingController(rootView: sheet)
        return (host.sizeThatFits(in: CGSize(width: 580, height: 1)).height, host.sizeThatFits(in: CGSize(width: 580, height: 2000)).height)
    }

    /// The smallest library window leaves about 605 points for this sheet.
    func testPreviewKeepsWarningsWholeInAShortWindow() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for index in 0..<40 { try f.write("Note \(index).md", "%% #travel \(String(repeating: "blue hour ", count: 30)) %%\n#travel") }
        try f.write("Trips.md", "#trips")
        try f.write("Broken.md", "---\ntags: [travel")
        try FileManager.default.createDirectory(at: f.file(".obsidian"), withIntermediateDirectories: false)
        let search = SavedSearch(name: "Trips", query: "tag:travel -tag:trips", scope: .library(f.library.id))
        let store = try await workspace(f, searches: [search, SavedSearch(name: "Everything", query: "tag:travel")])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertTrue(plan.merge && plan.uncheckedNotes)
        XCTAssertEqual(plan.rows.count, 40)
        let message = "Finish editing and wait for saves to complete before trying again."
        let ready = sheetHeights(store, plan)
        let failed = sheetHeights(store, plan, error: message)
        let worst = sheetHeights(store, plan, tag: String(repeating: "journey/", count: 30) + "end", error: message)
        // The lists give up space. Messages and names never do.
        XCTAssertLessThan(ready.least, ready.ideal)
        XCTAssertGreaterThan(failed.least, ready.least + 10)
        XCTAssertEqual(failed.least - ready.least, failed.ideal - ready.ideal, accuracy: 1)
        XCTAssertGreaterThan(worst.least, failed.least + 10)
        XCTAssertEqual(worst.least - failed.least, worst.ideal - failed.ideal, accuracy: 1)
        XCTAssertLessThanOrEqual(worst.least, 605)
        let result = try await store.applyTagRename(plan)
        XCTAssertLessThanOrEqual(sheetHeights(store, plan, result: result).least, 605)
    }

    /// With four notes, every row, the comparison and the results fit without scrolling.
    func testShortListsShowEveryRow() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for index in 0..<4 { try f.write("Note \(index).md", "---\ntags: [travel, trips]\n---\n") }
        try FileManager.default.createDirectory(at: f.file(".obsidian"), withIntermediateDirectories: false)
        let searches = [SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id)), SavedSearch(name: "All", query: "tag:travel")]
        let store = try await workspace(f, searches: searches)
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        let notes = (0..<4).map { "Note \($0).md" }
        XCTAssertEqual(plan.rows.map(\.id), notes)
        func check(_ result: TagRenameResult?, scrollers: Int) async throws {
            let sheet = TagRenameSheet(store: store, tag: "travel", scope: f.library.id, name: "trips", preview: plan,
                                       selected: plan.rows.first?.id, result: result)
            let host = NSHostingView(rootView: sheet)
            host.frame = CGRect(origin: .zero, size: host.fittingSize)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            let found = find(NSScrollView.self, in: host)
            XCTAssertEqual(found.count, scrollers)
            for scroll in found {
                let content = try XCTUnwrap(scroll.documentView).frame.height
                XCTAssertGreaterThan(content, 0)
                XCTAssertLessThanOrEqual(content, scroll.contentView.bounds.height + 1)
            }
            guard result == nil else { return }
            let table = try XCTUnwrap(find(NSTableView.self, in: host).first)
            XCTAssertEqual(table.numberOfRows, notes.count)
            XCTAssertEqual(table.rows(in: table.visibleRect), NSRange(location: 0, length: notes.count))
        }
        try await check(nil, scrollers: 3)
        let result = try await store.applyTagRename(plan)
        XCTAssertEqual(result.updated, notes)
        try await check(result, scrollers: 1)
    }

    func testEditShortcutsWorkOnceWithoutTheMenu() async throws {
        for active in [true, false] {
            var moves = [Int]()
            let host = NSHostingView(rootView: HStack { TagEditStepper(position: 0, count: 3, usesShortcuts: active) { moves.append($0) } })
            host.frame = CGRect(x: 0, y: 0, width: 300, height: 60)
            let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            for (key, typed, code) in [("]", "‘", UInt16(30)), ("[", "“", UInt16(33)), ("]", "‘", UInt16(30))] {
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option], timestamp: 0,
                                                           windowNumber: window.windowNumber, context: nil, characters: typed,
                                                           charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                // Handling it here stops AppKit from offering it to the menu.
                XCTAssertEqual(window.performKeyEquivalent(with: event), active, key)
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(moves, active ? [1, -1, 1] : [])
        }
    }

    private func hold(_ key: String, _ code: UInt16, in window: NSWindow) throws {
        for _ in 0..<3 {
            try window.sendEvent(XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: true, keyCode: code
            )))
        }
    }

    /// Ordinary macOS settings leave SwiftUI buttons out of the Tab order.
    func testTabReachesEveryActionAfterScrollingTheNotes() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for index in 10..<50 { try f.write("Roll \(index).md", "#travel and #travel/north") }
        try f.write("Trips.md", "#trips")
        let store = try await workspace(f, searches: [SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id))])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        let window = hiddenWindow(TagRenameSheet(store: store, tag: "travel", scope: f.library.id, name: "trips", preview: plan,
                                                 selected: plan.rows.first?.id), size: CGSize(width: 580, height: 560))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        func titles() throws -> [String] { try find(KeyboardButton.self, in: XCTUnwrap(window.contentView)).map(\.title) }
        func press(_ key: String, _ code: UInt16, modifiers: NSEvent.ModifierFlags = []) async throws {
            try window.sendPaneKey(key, code, modifiers: modifiers)
            try await Task.sleep(for: .milliseconds(30))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        func focused() -> String? { (window.firstResponder as? KeyboardButton)?.title }

        let list = try XCTUnwrap(find(NSTableView.self, in: XCTUnwrap(window.contentView)).first)
        XCTAssertTrue(window.makeFirstResponder(list))
        for _ in 0..<26 { try await press("\u{f701}", 125, modifiers: [.function, .numericPad]) }
        XCTAssertEqual(list.selectedRow, 26)

        // One lap: each action is a single stop, in reading order, then back to the list.
        var lap = [String]()
        for _ in 0..<12 {
            try await press("\t", 48)
            if window.firstResponder === list { break }
            if let title = focused() { lap.append(title) }
        }
        XCTAssertEqual(lap, ["Compare Full Note", "Back", "Cancel", "Merge Tags"])
        XCTAssertTrue(window.firstResponder === list)
        for title in ["Merge Tags", "Cancel", "Back", "Compare Full Note"] {
            try await press("\u{19}", 48, modifiers: .shift)
            XCTAssertEqual(focused(), title)
        }
        for _ in 0..<3 { try await press("\t", 48) }
        XCTAssertEqual(focused(), "Merge Tags")
        XCTAssertEqual(list.selectedRow, 26, "Leaving the list keeps the selected note")

        // Arrows no longer move the list. Return and held keys never start the merge.
        try await press("\u{f701}", 125, modifiers: [.function, .numericPad])
        XCTAssertEqual(list.selectedRow, 26)
        try await press("\r", 36)
        try hold("\r", 36, in: window)
        try hold(" ", 49, in: window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(try titles().contains("Merge Tags"))
        XCTAssertFalse(store.organizingItem)
        XCTAssertEqual(try f.read("Roll 10.md"), "#travel and #travel/north")

        // Space does, once. Holding it can’t carry on into the results.
        try window.sendPaneKey(" ", 49)
        try hold(" ", 49, in: window)
        for _ in 0..<500 where try !titles().contains("Done") { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try titles(), ["Done"])
        XCTAssertEqual(try f.read("Roll 49.md"), "#trips and #trips/north")
        for _ in 0..<100 where focused() == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(focused(), "Done")
        var closed = false
        let done = try XCTUnwrap(window.firstResponder as? KeyboardButton)
        done.onPress = { closed = true }
        try hold(" ", 49, in: window)
        XCTAssertFalse(closed)
        try window.sendPaneKey(" ", 49)
        XCTAssertTrue(closed)
    }

    func testTabReachesUpdateCollectionsWithoutANotesList() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Roll 10.md", "No tags")
        let store = try await workspace(f, searches: [SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id))])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertTrue(plan.rows.isEmpty)
        let window = hiddenWindow(TagRenameSheet(store: store, tag: "travel", scope: f.library.id, name: "trips", preview: plan),
                                  size: CGSize(width: 580, height: 560))
        defer { window.close() }
        func focused() -> String? { (window.firstResponder as? KeyboardButton)?.title }
        for _ in 0..<100 where focused() == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(focused(), "Back")
        for title in ["Cancel", "Update Collections"] {
            try window.sendPaneKey("\t", 48)
            XCTAssertEqual(focused(), title)
        }
        try window.sendPaneKey(" ", 49)
        for _ in 0..<500 where focused() != "Done" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(focused(), "Done")
        XCTAssertEqual(store.savedSearches.map(\.query), ["tag:trips"])
    }

    func testBackFromCollectionOnlyPreviewSelectsTheTagName() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Roll 10.md", "No tags")
        let search = SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id))
        let store = try await workspace(f, searches: [search])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertTrue(plan.rows.isEmpty)
        let window = hiddenWindow(TagRenameSheet(store: store, tag: "travel", scope: f.library.id, name: "trips", preview: plan),
                                  size: CGSize(width: 580, height: 560))
        defer { window.close() }
        for _ in 0..<200 where (window.firstResponder as? KeyboardButton)?.title != "Back" { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual((window.firstResponder as? KeyboardButton)?.title, "Back")
        try window.sendPaneKey(" ", 49)
        for _ in 0..<200 where !(window.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(10)) }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertEqual(editor.string, "trips")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 5))
        XCTAssertEqual(store.savedSearches, [search])
    }

    func testBackReturnsToTheTagName() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Roll 10.md", "#travel")
        let store = try await workspace(f, searches: [])
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        let window = hiddenWindow(TagRenameSheet(store: store, tag: "travel", scope: f.library.id, name: "trips", preview: plan,
                                                 selected: plan.rows.first?.id), size: CGSize(width: 580, height: 560))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        for _ in 0..<12 where (window.firstResponder as? KeyboardButton)?.title != "Back" {
            window.selectNextKeyView(nil)
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual((window.firstResponder as? KeyboardButton)?.title, "Back")
        try window.sendPaneKey(" ", 49)
        for _ in 0..<100 where !(window.firstResponder is NSTextView) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "trips")
    }

    /// A background test window needs help reproducing the handoff to Cancel when Back disappears.
    func testBackFromARealPreviewKeepsFocusInTheTagName() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for index in 10..<13 { try f.write("Roll \(index).md", "#travel") }
        let store = try await workspace(f, searches: [])
        defer { store.shutdownMonitoring() }
        let window = hiddenWindow(TagRenameSheet(store: store, tag: "travel", scope: f.library.id), size: CGSize(width: 580, height: 560))
        defer { window.close() }
        func focused() -> String? {
            (window.firstResponder as? KeyboardButton)?.title ?? (window.firstResponder as? NSTextView).map { "Name: " + $0.string }
        }
        func wait(for expected: String, line: UInt = #line) async throws {
            for _ in 0..<200 where focused() != expected { try await Task.sleep(for: .milliseconds(10)) }
            // Check the settled responder, after the sheet finishes updating.
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(focused(), expected, line: line)
        }
        func showPreview(line: UInt = #line) async throws -> NSTableView {
            let key = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            ))
            // Preview Changes turns on once the sheet sees the typed name.
            for _ in 0..<100 {
                if window.performKeyEquivalent(with: key) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            for _ in 0..<200 where !(window.firstResponder is NSTableView) { try await Task.sleep(for: .milliseconds(10)) }
            return try XCTUnwrap(window.firstResponder as? NSTableView, line: line)
        }

        try await wait(for: "Name: ")
        (window.firstResponder as? NSTextView)?.insertText("trips", replacementRange: NSRange(location: NSNotFound, length: 0))
        var handedOver = 0
        let observer = window.observe(\.firstResponder) { window, _ in
            MainActor.assumeIsolated {
                guard window.firstResponder === window, let cancel = keyboardButton("Cancel", in: window) else { return }
                if window.makeFirstResponder(cancel) { handedOver += 1 }
            }
        }
        defer { observer.invalidate() }

        // From the keyboard, on the first note.
        _ = try await showPreview()
        for _ in 0..<2 { try window.sendPaneKey("\t", 48) }
        XCTAssertEqual(focused(), "Back")
        handedOver = 0
        try window.sendPaneKey(" ", 49)
        try await wait(for: "Name: trips")
        XCTAssertGreaterThan(handedOver, 0)

        // With the mouse, on the last note. The list has focus this time.
        let list = try await showPreview()
        list.selectRowIndexes([list.numberOfRows - 1], byExtendingSelection: false)
        try XCTUnwrap(keyboardButton("Back", in: window)).performClick(nil)
        try await wait(for: "Name: trips")

        // Tab still leaves the field in both directions, and focus stays where it was put.
        try window.sendPaneKey("\t", 48)
        try await wait(for: "Cancel")
        try window.sendPaneKey("\u{19}", 48, modifiers: .shift)
        try await wait(for: "Name: trips")
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText("trip", replacementRange: editor.selectedRange())
        try await wait(for: "Name: trip")
    }

    func testReturnAndEscapeWorkFromAnywhereInTheSheet() async throws {
        var pressed = [String]()
        let window = hiddenWindow(VStack {
            TextField("Name", text: .constant("trips"))
            List(["A", "B"], id: \.self, selection: .constant("A")) { Text($0) }
            KeyboardActionButton(title: "Cancel", key: .escape) { pressed.append("Cancel") }
            KeyboardActionButton(title: "Preview Changes", key: .return) { pressed.append("Preview") }
            KeyboardActionButton(title: "Merge Tags") { pressed.append("Merge") }
        }, size: CGSize(width: 300, height: 300))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(50))
        let content = try XCTUnwrap(window.contentView)
        let buttons = find(KeyboardButton.self, in: content)
        XCTAssertEqual(buttons.map(\.keyEquivalent), ["\u{1b}", "\r", ""])
        let field = try XCTUnwrap(find(NSTextField.self, in: content).first(where: \.isEditable))
        let list = try XCTUnwrap(find(NSTableView.self, in: content).first)
        let cancel = try XCTUnwrap(buttons.first { $0.title == "Cancel" })
        let merge = try XCTUnwrap(buttons.first { $0.title == "Merge Tags" })
        for place in [field, list, cancel, merge] as [NSView] {
            // The sheet uses a SwiftUI default button beside its text field.
            for (key, code, expected) in [("\r", UInt16(36), "Preview"), ("\u{1b}", UInt16(53), "Cancel")] where place !== field || expected == "Cancel" {
                pressed = []
                XCTAssertTrue(window.makeFirstResponder(place))
                try window.sendPaneKey(key, code)
                try await Task.sleep(for: .milliseconds(20))
                XCTAssertEqual(pressed, [expected], "\(type(of: place)) \(expected)")
            }
        }
    }

    func testFullNoteMatchesThePreviewedVersion() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("A.md", "# Film\r\n`#travel` #travel\r\n")
        let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        let note = try plan.fullNote("A.md")
        XCTAssertEqual(Data(note.before.utf8), Data("# Film\r\n`#travel` #travel\r\n".utf8))
        XCTAssertEqual(Data(note.after.utf8), Data("# Film\r\n`#travel` #trips\r\n".utf8))
        XCTAssertThrowsError(try plan.fullNote("Missing.md"))
        try f.write("A.md", "#travel edited")
        XCTAssertThrowsError(try plan.fullNote("A.md")) { XCTAssertTrue($0 is TagRenamePreview.Stale) }
        XCTAssertEqual(try f.read("A.md"), "#travel edited")
    }

    func testReceiptNamesEveryCollectionOutcome() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for path in ["A.md", "B.md"] { try f.write(path, "#travel") }
        let folder = f.base.appendingPathComponent("Second")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let other = LibraryRecord(displayName: "Second", rootPath: folder.path, rootIdentity: LibraryRootIdentity.capture(at: folder))
        let local = SavedSearch(name: "Local", query: "tag:travel has:task", scope: .library(f.library.id))
        let all = SavedSearch(name: "All", query: "tag:travel")
        let store = try await workspace(f, searches: [local, all], other: other)
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        let before = TagRenamePresentation(plan: plan, tag: "travel")
        XCTAssertEqual(before.summary, "2 notes · 1 collection · Includes nested tags")
        XCTAssertEqual(before.warning, "There’s no automatic undo. Updated notes lose their approval.")
        XCTAssertEqual(plan.collections.map(\.id), [local.id, all.id])
        let planLocal = try XCTUnwrap(plan.collections.first { $0.id == local.id })
        XCTAssertEqual(before.collection(planLocal), .init(state: .changes, name: "Local", scope: local.scope, rule: "tag:trips has:task", previous: "tag:travel has:task"))
        let reason = "It searches every library. Other libraries may still use #travel."
        let planAll = try XCTUnwrap(plan.collections.first { $0.id == all.id })
        XCTAssertEqual(before.collection(planAll), .init(state: .kept, name: "All", scope: .allLibraries, rule: "Stays tag:travel", detail: reason))

        // One note fails, so neither filter moves yet.
        let partial = try await store.applyTagRename(plan) { if $0 == "B.md" { throw ItemOperationError.changed } }
        let waiting = TagRenamePresentation(plan: plan, tag: "travel", result: partial)
        XCTAssertEqual(waiting.title, "This rename isn’t finished")
        XCTAssertEqual(waiting.summary, "1 of 2 notes updated")
        XCTAssertEqual(waiting.problems, [.init(id: "B.md", reason: "Changed on disk")])
        XCTAssertEqual(waiting.collection(planLocal).rule, "Still uses tag:travel has:task")
        XCTAssertNil(waiting.followUp)
        try await settle(store, f)

        // The retry's receipt covers both tries.
        let retry = try await store.previewTagRename(rename, in: f.library, retry: plan.retry(partial.notes))
        let result = try await store.applyTagRename(retry)
        let done = TagRenamePresentation(plan: retry, tag: "travel", result: result)
        XCTAssertEqual(done.title, "Renamed #travel to #trips")
        XCTAssertEqual(done.summary, "2 notes updated · 1 collection updated")
        XCTAssertEqual(result.updated, ["A.md", "B.md"])
        XCTAssertNil(done.problemSummary)
        XCTAssertNil(done.followUp)
        XCTAssertEqual(retry.collections.map(\.id), [local.id, all.id])
        let retryLocal = try XCTUnwrap(retry.collections.first { $0.id == local.id })
        XCTAssertEqual(done.collection(retryLocal), .init(state: .updated, name: "Local", scope: local.scope, rule: "Now uses tag:trips has:task", previous: "tag:travel has:task"))
        let retryAll = try XCTUnwrap(retry.collections.first { $0.id == all.id })
        XCTAssertEqual(done.collection(retryAll), .init(state: .kept, name: "All", scope: .allLibraries, rule: "Still uses tag:travel", detail: reason))
        // What it says is what a relaunch reads.
        XCTAssertEqual(PersistenceStore(fileURL: f.state).load().savedSearches.map(\.query), ["tag:trips has:task", "tag:travel"])
    }

    func testReceiptShowsFiltersAConflictLeftBehind() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let searches = ["One", "Two", "Three"].map { SavedSearch(name: $0, query: "tag:travel", scope: .library(f.library.id)) }
        let store = try await workspace(f, searches: searches)
        defer { store.shutdownMonitoring() }
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertEqual(TagRenamePresentation(plan: plan, tag: "travel").warning, "Only collection filters will change. There’s no automatic undo.")
        try store.removeCollection(searches[1].id)
        var edited = searches[2]
        edited.query = "tag:beach"
        edited.name = "Beaches"
        edited.scope = .allLibraries
        try store.saveCollection(edited, replacing: searches[2])
        let result = try await store.applyTagRename(plan)
        let words = TagRenamePresentation(plan: plan, tag: "travel", result: result)
        XCTAssertFalse(words.finished)
        XCTAssertEqual(plan.collections.map { words.collection($0).rule }, ["Still uses tag:travel", "Removed", "Uses tag:beach"])
        XCTAssertEqual(plan.collections.map { words.collection($0).name }, ["One", "Two", "Beaches"])
        let planEdited = try XCTUnwrap(plan.collections.first { $0.id == searches[2].id })
        XCTAssertEqual(words.collection(planEdited).scope, .allLibraries)
        XCTAssertEqual(words.scopeTitle(.allLibraries) { _ in nil }, "All Libraries")
        XCTAssertEqual(words.scopeTitle(.library(f.library.id)) { _ in nil }, "This library")
        XCTAssertEqual(words.scopeTitle(.library(UUID())) { _ in "Second" }, "Second")
        XCTAssertEqual(words.scopeTitle(.library(UUID())) { _ in nil }, "Another library")
    }

    func testExcludedFoldersDontAskForAttention() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("A.md", "#travel")
        try FileManager.default.createDirectory(at: f.file(".obsidian"), withIntermediateDirectories: false)
        let all = SavedSearch(name: "All", query: "tag:travel")
        let local = SavedSearch(name: "Local", query: "tag:travel", scope: .library(f.library.id))
        let store = try await workspace(f, searches: [all, local])
        defer { store.shutdownMonitoring() }
        let quiet = try await store.previewTagRename(rename, in: f.library)
        XCTAssertEqual(quiet.excluded, [.init(id: ".obsidian", isFolder: true)])
        XCTAssertTrue(quiet.skipped.isEmpty)
        XCTAssertFalse(quiet.uncheckedNotes)
        // The All Libraries filter still needs complete coverage to follow the tag.
        XCTAssertTrue(quiet.incompleteCoverage)
        let quietRow = try XCTUnwrap(quiet.collections.first { $0.id == all.id })
        XCTAssertNil(quietRow.change)
        XCTAssertEqual(quietRow.reason, "It searches every library. Excluded items may still use #travel.")
        let words = TagRenamePresentation(plan: quiet, tag: "travel")
        XCTAssertNil(words.problemSummary)
        XCTAssertEqual(words.exclusionTitle, "1 excluded folder · .obsidian")

        try f.write("Broken.md", "---\ntags: [travel")
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertTrue(plan.uncheckedNotes)
        let planRow = try XCTUnwrap(plan.collections.first { $0.id == all.id })
        XCTAssertEqual(planRow.reason, "It searches every library. Notes that weren’t checked may still use #travel.")
        let result = try await store.applyTagRename(plan)
        let done = TagRenamePresentation(plan: plan, tag: "travel", result: result)
        XCTAssertTrue(done.finished)
        XCTAssertEqual(done.summary, "1 note updated · 1 collection updated")
        XCTAssertEqual(done.problems.map(\.id), ["Broken.md"])
        XCTAssertEqual(done.followUp, "If these items use #travel, rename it again once they’re ready.")
    }

    func testNewExclusionMakesThePreviewStale() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("A.md", "#travel")
        let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        try FileManager.default.createDirectory(at: f.file(".hidden"), withIntermediateDirectories: false)
        XCTAssertThrowsError(try plan.apply(stateURL: f.state, openNote: nil))
        XCTAssertEqual(try f.read("A.md"), "#travel")
    }

    func testPreviewRechecksAFolderThatBecomesAVault() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("Hidden.md", "%% #travel %%")
        let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        XCTAssertEqual(plan.rows.map(\.hiddenCount), [0])
        let inode = try fileNumber(f.file("Hidden.md"))
        try FileManager.default.createDirectory(at: f.file(".obsidian"), withIntermediateDirectories: false)
        // The new excluded folder alone would leave the path out.
        XCTAssertThrowsError(try plan.apply(stateURL: f.state, openNote: nil)) {
            XCTAssertEqual(($0 as? TagRenamePreview.Stale)?.path, "Hidden.md")
        }
        XCTAssertEqual(try f.read("Hidden.md"), "%% #travel %%")
        XCTAssertEqual(try fileNumber(f.file("Hidden.md")), inode)
    }

    private func fileNumber(_ url: URL) throws -> Int {
        try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
    }

    func testPreviewMarksHiddenTextOnlyInVaults() throws {
        for vault in [true, false] {
            let f = try Fixture()
            defer { f.cleanup() }
            // Only a real settings folder at the root makes a vault.
            let settings = vault ? ".obsidian" : "West/.obsidian"
            try FileManager.default.createDirectory(at: f.file(settings), withIntermediateDirectories: false)
            if !vault { try FileManager.default.createSymbolicLink(at: f.file(".obsidian"), withDestinationURL: f.file("East")) }
            let hidden = "# Plan\n\n%%\nKeep `#travel` #travel\n%%\n"
            try f.write("Hidden.md", hidden)
            try f.write("Open.md", "#travel")
            let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
            XCTAssertEqual(plan.rows.map(\.id), ["Hidden.md", "Open.md"])
            XCTAssertEqual(plan.rows.map(\.count), [1, 1])
            XCTAssertEqual(plan.rows.map(\.hiddenCount), vault ? [1, 0] : [0, 0])
            if vault {
                // The warning belongs to this preview. Check again if it no longer applies.
                let inode = try fileNumber(f.file("Hidden.md"))
                try FileManager.default.moveItem(at: f.file(".obsidian"), to: f.file("Old"))
                XCTAssertThrowsError(try plan.apply(stateURL: f.state, openNote: nil)) {
                    XCTAssertEqual(($0 as? TagRenamePreview.Stale)?.path, "Hidden.md")
                }
                XCTAssertEqual(try f.read("Hidden.md"), hidden)
                XCTAssertEqual(try fileNumber(f.file("Hidden.md")), inode)
                try FileManager.default.moveItem(at: f.file("Old"), to: f.file(".obsidian"))
            }
            XCTAssertTrue(try plan.apply(stateURL: f.state, openNote: nil).remaining.isEmpty)
            XCTAssertEqual(try f.read("Hidden.md"), "# Plan\n\n%%\nKeep `#travel` #trips\n%%\n")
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
        XCTAssertEqual(plan.excluded, [.init(id: "East", isFolder: true)])
        XCTAssertEqual(plan.skipped, [
            "Draft.md": "Unsaved changes", "Lock.md": "Read-only file or folder",
            "Cloud.md": "Not downloaded from iCloud", "Sky.md": "Not downloaded from iCloud",
            "Invalid.md": "Couldn’t read a complete UTF-8 note safely", "Huge.md": "Too large to edit safely"
        ])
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
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("Finish editing"), error.localizedDescription)
        }
        XCTAssertEqual(try f.read("Note.md"), "#trips")
        XCTAssertEqual(store.sourceEditor.text, "Keep this")
        let blocked = try await store.previewTagRename(reverse.rename, in: f.library)
        XCTAssertNotNil(blocked.skipped["Note.md"])
        let task = Task { try await store.previewTagRename(rename, in: f.library) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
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
        let edit = try XCTUnwrap(change.edits.first)
        let after = try XCTUnwrap(edit.after)
        XCTAssertTrue(edit.before.text.contains("#travel"))
        XCTAssertTrue(after.text.contains("#trips"))
        XCTAssertFalse((edit.before.text + after.text).contains("\u{fffd}"))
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
        XCTAssertEqual(result.failureReasons, ["B.md": "Cancelled before saving", "C.md": "Cancelled before saving"])
        XCTAssertEqual(try f.read("A.md"), "#trips")
        try f.write("New.md", "#travel")
        let retry = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state, retry: plan.retry(result))
        XCTAssertFalse(retry.merge)
        XCTAssertEqual(retry.rows.map(\.id), ["B.md", "C.md"])
        XCTAssertTrue(try retry.apply(stateURL: f.state, openNote: nil).remaining.isEmpty)
        XCTAssertEqual(try f.read("New.md"), "#travel")
        XCTAssertEqual(try f.read("C.md"), "#trips")
    }

    func testReviewResetDuringApplyStopsTheNextWrite() throws {
        for reset in [LibraryRecord.PendingReviewReset.inboxOnly, .queueAndInbox] {
            let f = try Fixture()
            defer { f.cleanup() }
            for name in ["A.md", "B.md"] { try f.write(name, "#travel") }
            let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
            let persistence = PersistenceStore(fileURL: f.state)
            let result = try plan.apply(stateURL: f.state, openNote: nil) { path in
                if path == "B.md" {
                    var snapshot = persistence.load()
                    snapshot.libraries[0].pendingReviewReset = reset
                    try persistence.save(snapshot)
                }
            }
            XCTAssertEqual(persistence.load().libraries.first?.pendingReviewReset, reset)
            XCTAssertEqual(result.remaining, ["B.md"])
            XCTAssertEqual(try f.read("A.md"), "#trips")
            XCTAssertEqual(try f.read("B.md"), "#travel")
        }
    }

    func testRemovedRegistrationDuringApply() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        for name in ["A.md", "B.md"] { try f.write(name, "#travel") }
        let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        let result = try plan.apply(stateURL: f.state, openNote: nil) { path in
            if path == "B.md" {
                try PersistenceStore(fileURL: f.state).save(AppStateSnapshot(libraries: [], selectedSidebar: .allLibraries, currentDocument: nil, appearance: .default))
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
        let offlineAll = try XCTUnwrap(offline.collections.first { $0.id == all.id })
        XCTAssertNil(offlineAll.change)
        XCTAssertEqual(plan.collections.map(\.id), [local.id, all.id])
        let planLocal = try XCTUnwrap(plan.collections.first { $0.id == local.id })
        XCTAssertTrue(planLocal.contradiction)
        let planAll = try XCTUnwrap(plan.collections.first { $0.id == all.id })
        XCTAssertNotNil(planAll.reason)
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
        let skippedAll = try XCTUnwrap(skipped.collections.first { $0.id == all.id })
        XCTAssertNil(skippedAll.change)
        let skippedLocal = try XCTUnwrap(skipped.collections.first { $0.id == local.id })
        XCTAssertNotNil(skippedLocal.change)
        try f.write("Broken.md", "Plain text")
        store.selectSidebar(.collection(all.id))
        let plan = try await store.previewTagRename(rename, in: f.library)
        XCTAssertFalse(plan.incompleteCoverage)
        let planRow = try XCTUnwrap(plan.collections.first { $0.id == all.id })
        XCTAssertEqual(planRow.change?.newQuery, "tag:trips ")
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
            let words = TagRenamePresentation(plan: retry, tag: "travel", result: retried)
            XCTAssertEqual(words.title, "Renamed #travel to #trips")
            XCTAssertEqual(retried.updated, ["Plan.md"])
            XCTAssertEqual(words.followUp, "Some notes weren’t part of this retry and may still use #travel.")
            XCTAssertEqual(store.savedSearches.first?.query, "tag:trips")
            XCTAssertEqual(try f.read("New.md"), "#travel")
        }
    }

    func testAllLibrariesRechecksCoverageAfterWrites() async throws {
        for path in ["New.md", "Existing.md"] {
            let f = try Fixture()
            defer { f.cleanup() }
            for note in ["A.md", "B.md"] { try f.write(note, "#travel") }
            try f.write("Existing.md", "No tag")
            let search = SavedSearch(name: "All", query: "tag:travel")
            let store = try await workspace(f, searches: [search])
            defer { store.shutdownMonitoring() }
            let plan = try await store.previewTagRename(rename, in: f.library)
            XCTAssertNotNil(plan.collections.first?.change)
            let file = f.file(path)
            let result = try await store.applyTagRename(plan) { note in
                if note == "B.md" { try Data("#travel".utf8).write(to: file) }
            }
            XCTAssertEqual(result.collections, .conflict)
            XCTAssertEqual(result.updated, ["A.md", "B.md"])
            XCTAssertEqual(try f.read("A.md"), "#trips")
            XCTAssertEqual(try f.read("B.md"), "#trips")
            XCTAssertEqual(try f.read(path), "#travel")
            XCTAssertEqual(store.savedSearches, [search])
        }
    }

    func testVaultEnabledDuringRenameRequiresNewHiddenPreview() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.write("A.md", "#travel")
        try f.write("B.md", "%% #travel %%")
        try f.write("C.md", "#travel")
        let plan = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state)
        XCTAssertEqual(plan.rows.map(\.hiddenCount), [0, 0, 0])
        let result = try plan.apply(stateURL: f.state, openNote: nil) { path in
            if path == "B.md" { try FileManager.default.createDirectory(at: f.file(".obsidian"), withIntermediateDirectories: false) }
        }
        XCTAssertEqual(result.remaining, ["B.md", "C.md"])
        XCTAssertEqual(try f.read("A.md"), "#trips")
        XCTAssertEqual(try f.read("B.md"), "%% #travel %%")
        XCTAssertEqual(try f.read("C.md"), "#travel")
        let retry = try TagRenamePreview(library: f.library, rename: rename, stateURL: f.state, retry: plan.retry(result))
        XCTAssertEqual(retry.rows.map(\.hiddenCount), [1, 0])
        XCTAssertTrue(try retry.apply(stateURL: f.state, openNote: nil).remaining.isEmpty)
        XCTAssertEqual(try f.read("B.md"), "%% #trips %%")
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
                for _ in 0..<200 where log.rows().last != ["A.md", "B.md"] { try await Task.sleep(for: .milliseconds(10)) }
                XCTAssertEqual(log.rows().last, ["A.md", "B.md"], "The recorder stopped before the index sync")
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
        let words = TagRenamePresentation(plan: plan, tag: "travel", result: result)
        XCTAssertFalse(words.finished)
        let planRow = try XCTUnwrap(plan.collections.first { $0.id == search.id })
        XCTAssertEqual(words.collection(planRow).rule, "Still uses tag:travel")
        XCTAssertEqual(result.collections.message(savedNotes: false), "Couldn’t save the collection changes. No collections were updated.")
        XCTAssertEqual(result.collections.message(savedNotes: true), "Couldn’t save the collection changes. No collections were updated. Saved notes keep their changes.")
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
        let planRow = try XCTUnwrap(plan.collections.first { $0.id == searches[0].id })
        XCTAssertNotNil(planRow.reason)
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
        XCTAssertTrue(plan.rows.isEmpty)
        let barrier = ScanBarrier()
        barrier.arm()
        let first = Task {
            try await store.applyTagRename(plan, beforeCollectionValidation: { barrier.onBeforeOpenRoot() })
        }
        do {
            defer { barrier.releasePausedScan() }
            if await waitUntil(condition: { barrier.scansSinceArm > 0 }) {
                XCTAssertTrue(store.organizingItem)
                do {
                    _ = try await store.applyTagRename(plan)
                    XCTFail("A second change started")
                } catch ItemOperationError.changed {
                    // The first rename still owns the operation.
                } catch {
                    XCTFail("Unexpected second rename error: \(error)")
                }
            } else {
                XCTFail("The first rename never reached collection validation")
            }
        }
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
        let before = TagRenamePresentation(plan: retry, tag: "travel")
        XCTAssertTrue(before.changesNothing)
        XCTAssertEqual(before.problems, [.init(id: "B.md", reason: "No longer available")])
        let retryRow = try XCTUnwrap(retry.collections.first { $0.id == search.id })
        XCTAssertEqual(before.collection(retryRow).rule, "Stays tag:travel")
        let result = try await store.applyTagRename(retry)
        XCTAssertEqual(result.collections, .pendingNotes)
        let words = TagRenamePresentation(plan: retry, tag: "travel", result: result)
        XCTAssertFalse(words.finished)
        XCTAssertEqual(words.summary, "1 of 2 notes updated")
        XCTAssertEqual(words.collection(retryRow).rule, "Still uses tag:travel")
        XCTAssertEqual(store.savedSearches, [search])
    }

    func testRenamingTheOpenNoteUpdatesAllLibraries() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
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

@MainActor private func find<T: NSView>(_: T.Type, in view: NSView) -> [T] {
    (view as? T).map { [$0] } ?? view.subviews.flatMap { find(T.self, in: $0) }
}

@MainActor private func keyboardButton(_ title: String, in window: NSWindow) -> KeyboardButton? {
    guard let content = window.contentView else { return nil }
    return find(KeyboardButton.self, in: content).first { $0.title == title }
}
