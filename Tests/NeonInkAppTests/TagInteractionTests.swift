import AppKit
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class TagInteractionTests: XCTestCase {
    func testSuggestionScopePreservesUnavailableStates() {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        let other = LibraryRecord(displayName: "Other", rootPath: "/tmp/Other")
        func scope(_ state: FullTextSearchState, rebuilding: Bool = false, offline: Set<UUID> = [], id: UUID? = nil) -> [LibraryRecord] {
            FullTextSearchView.suggestionScope(state: state, rebuilding: rebuilding, libraryID: id, libraries: [library, other], offline: offline)
        }
        XCTAssertTrue(scope(.idle, rebuilding: true).isEmpty)
        XCTAssertTrue(scope(.indexing(progress: nil, message: nil)).isEmpty)
        XCTAssertTrue(scope(.error("Unavailable")).isEmpty)
        XCTAssertTrue(scope(.idle, offline: [library.id, other.id]).isEmpty)
        XCTAssertTrue(scope(.idle, offline: [library.id], id: library.id).isEmpty)
        XCTAssertEqual(scope(.searching, offline: [library.id]).map(\.id), [other.id])
        XCTAssertEqual(scope(.searching).map(\.id), [library.id, other.id])
        XCTAssertEqual(scope(.searching, id: other.id).map(\.id), [other.id])
    }

    func testFilterChoicesRespectCaretNegationAndLiteralSearch() throws {
        let query = "tag:travel -HaS:a blue"
        let caret = try XCTUnwrap(query.range(of: "-HaS:a")).upperBound
        let input = try XCTUnwrap(TagInput(query, caret: caret))
        XCTAssertEqual(input.filterChoices.map(\.name), ["-has:attachment"])
        let (result, position, _) = input.replacing(in: query, with: input.filterChoices.first?.name)
        XCTAssertEqual(result, "tag:travel -has:attachment  blue")
        XCTAssertEqual(result[position...], " blue")
        XCTAssertEqual(input.replacing(in: query, with: nil).0, #"tag:travel "-HaS:a"  blue"#)
        XCTAssertNil(TagInput(#""has:""#))
        XCTAssertNil(TagInput("has:", anyToken: true))
        let choices = try XCTUnwrap(TagInput("has:")?.filterChoices)
        XCTAssertEqual(choices.map(\.name), ["has:task", "has:attachment", "-has:task", "-has:attachment"])
        XCTAssertEqual(choices.map(\.title), ["Unfinished tasks", "Links to local files", "No unfinished tasks", "No links to local files"])
        XCTAssertEqual(choices.map(\.detail), choices.map(\.name))
        XCTAssertEqual(TagInput("-has:t")?.filterChoices.map(\.title), ["No unfinished tasks"])
        let dates = try XCTUnwrap(TagInput("modified:")?.filterChoices)
        XCTAssertEqual(dates.map(\.title), ["Today", "Yesterday", "Last 7 days", "Choose Dates…"])
        XCTAssertEqual(dates.map(\.opensDates), [false, false, false, true])
        XCTAssertEqual(TagInput("-modified:")?.filterChoices.map(\.title), ["Not today", "Not yesterday", "Not in the last 7 days", "Exclude Dates…"])
        XCTAssertEqual(TagInput("modified:2026-12")?.filterChoices.map(\.title), ["Choose Dates…"])
        XCTAssertEqual(TagInput("has:task")?.filterChoices.count, 0)
        XCTAssertEqual(TagInput("modified:7d")?.filterChoices.count, 0)
        // A filter left unfinished behind the caret still needs an answer.
        XCTAssertEqual(TagInput("has: film")?.token, "has:")
        XCTAssertEqual(TagInput("has: modified:")?.token, "modified:")
        XCTAssertEqual(TagInput("has: has:task")?.token, "has:")
        XCTAssertNil(TagInput(#""has:" film"#))
        XCTAssertEqual(TagInput("modified:today")?.filterChoices.count, 0)
        XCTAssertEqual(TagInput("has:foo")?.filterChoices.count, 0)
        XCTAssertTrue(FullTextSearchView.queryAccessibilityHint(completing: true, input: input, hasChoices: true).contains("Control Return"))
    }

    func testExplicitChoiceOnlyForOneValidHashtag() throws {
        for input in ["#", "##heading", "#123", "#travel/", "#travel and", "\"#travel\"", "word#travel", "#travel.", "`#code`", "\"word tag:\""] {
            XCTAssertNil(TagInput(input), input)
            XCTAssertNil(TagInput(input, anyToken: true), input)
        }
        let hash = try XCTUnwrap(TagInput("  #Travel/Iceland "))
        XCTAssertTrue(hash.isHash)
        XCTAssertEqual(hash.prefix, "travel/iceland")
        XCTAssertTrue(hash.options([]).isEmpty)
        XCTAssertTrue(try XCTUnwrap(TagInput("tag:")).unfinished)
        XCTAssertFalse(try XCTUnwrap(TagInput("tag:unknown")).unfinished)
    }

    func testInventoryScopeAndCompletionChoices() throws {
        var library = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        let key = TagInventoryKey(libraries: [library], revision: 1)
        library.lastDocumentPath = "Daybreak.md"
        XCTAssertEqual(key, TagInventoryKey(libraries: [library], revision: 1))
        XCTAssertTrue(key.sameScope(as: TagInventoryKey(libraries: [library], revision: 2)))
        library.exclusions.append("Archive")
        XCTAssertFalse(key.sameScope(as: TagInventoryKey(libraries: [library], revision: 2)))

        XCTAssertNil(TagInput("tag:tra film"))
        // Every filter that holds Save Collection offers a way to finish it.
        let numeric = try XCTUnwrap(TagInput("-tag:#2026/"))
        XCTAssertTrue(numeric.unfinished)
        let coast = TagSuggestion(name: "2026/coast", count: 1)
        XCTAssertEqual(numeric.options([coast]), [coast])
        let completed = numeric.replacing(in: "-tag:#2026/", with: coast.name).query
        XCTAssertEqual(DocumentSearchQuery(parsing: completed).excludedTags, ["2026/coast"])
        let nested = "-tag:#Travel/ film"
        let branch = try XCTUnwrap(TagInput(nested))
        XCTAssertEqual(branch.token, DocumentSearchQuery.unfinishedFilter(in: nested))
        XCTAssertEqual(branch.prefix, "travel/")
        XCTAssertEqual(branch.replacing(in: nested, with: "travel/iceland").0, "-tag:travel/iceland  film")
        for invalid in ["tag:/ film", "tag:travel// film"] {
            XCTAssertNil(TagInput(invalid), invalid)
            XCTAssertNil(DocumentSearchQuery.unfinishedFilter(in: invalid), invalid)
        }
        XCTAssertEqual(TagInput("tag:tra film", anyToken: true)?.prefix, "tra")
        let inventory = ["film", "travel", "travel/iceland"].map { TagSuggestion(name: $0, count: 2) }
        XCTAssertEqual(TagInput("#Travel")?.options(inventory), [inventory[1]])
        XCTAssertEqual(TagInput("tag:tra")?.options(inventory), Array(inventory.dropFirst()))
        XCTAssertEqual(TagInput("tag:travel")?.options(inventory), [])
        XCTAssertEqual(TagInput("-tag:travel/")?.options(inventory), [inventory[2]])
    }

    func testCompletionPreservesSurroundingQueryAndCaret() throws {
        let two = "tag: blue tag:tra"
        XCTAssertEqual(TagInput(two)?.replacing(in: two, with: "travel").0, "tag: blue tag:travel ")
        let query = "\"blue hour\" tag:film   -tag:ar tag:travel"
        let end = try XCTUnwrap(query.range(of: "-tag:ar")).upperBound
        let completion = try XCTUnwrap(TagInput(query, caret: end))
        let (result, caret, added) = completion.replacing(in: query, with: "archived")
        XCTAssertTrue(added)
        XCTAssertEqual(result, "\"blue hour\" tag:film   -tag:archived  tag:travel")
        XCTAssertEqual(result[caret...], " tag:travel")
        XCTAssertEqual(completion.replacing(in: query, with: nil).0, "\"blue hour\" tag:film   \"-tag:ar\"  tag:travel")
    }

    func testNextWordHasRoomWithoutPilingUpSpaces() throws {
        for (query, expected, rest, added) in [
            ("has:", "has:task ", "", true),
            ("has: ", "has:task ", "", false),
            ("has: film", "has:task  film", " film", true),
            ("has:  film", "has:task  film", " film", false),
            ("has:\tfilm", "has:task \tfilm", "\tfilm", true)
        ] {
            let result = try XCTUnwrap(TagInput(query, caret: query.index(query.startIndex, offsetBy: 4))).replacing(in: query, with: "has:task")
            XCTAssertEqual(result.query, expected)
            XCTAssertEqual(String(result.query[result.caret...]), rest, query)
            XCTAssertEqual(result.added, added, query)
        }
        let hash = "  #Travel/Iceland "
        let tag = try XCTUnwrap(TagInput(hash)).replacing(in: hash, with: "travel/iceland")
        XCTAssertEqual(tag.query, "  tag:travel/iceland ")
        XCTAssertEqual(tag.caret, tag.query.endIndex)
        XCTAssertFalse(tag.added)
    }

    func testSavingLeavesOutOnlyUnusedAddedSpaces() throws {
        func accept(_ query: String, _ edits: [String] = []) throws -> String {
            var spaces = AddedSpaces()
            let result = try XCTUnwrap(TagInput(query, caret: query.range(of: "has:")?.upperBound)).replacing(in: query, with: "has:task")
            if result.added { spaces.add(before: result.caret, in: result.query) }
            for edit in edits { spaces.update(to: edit) }
            return spaces.removed(from: edits.last ?? result.query)
        }
        XCTAssertEqual(try accept("has:"), "has:task")
        XCTAssertEqual(try accept("has: film"), "has:task film")
        XCTAssertEqual(try accept("has:", ["has:task A", "has:task Aurora"]), "has:task Aurora")
        XCTAssertEqual(try accept("has:", ["has:task A", "has:task "]), "has:task")
        // Edits around it move the space. Typed spaces always stay.
        XCTAssertEqual(try accept("has: film", ["café has:task  film", "café has:task  film  blue "]), "café has:task film  blue ")
        XCTAssertEqual(try accept("  dawn  has:"), "  dawn  has:task")
        XCTAssertEqual(try accept("has:", ["has:task", "has:task "]), "has:task ")
        XCTAssertEqual(try accept("has: "), "has:task ")
        for typed in ["has:task \u{301}", "has:task \u{301} film"] {
            XCTAssertEqual(Array(try accept("has:", [typed]).utf8), Array(typed.utf8))
        }
        for pasted in ["aurora ", "hello aurora ", "personal task "] { XCTAssertEqual(try accept("has:", [pasted]), pasted) }

        let original = "has:task "
        let pasted = "has:other task "
        var selected = AddedSpaces()
        selected.add(before: original.endIndex, in: original)
        var inserted = selected
        selected.update(to: pasted, editedRange: NSRange(location: 0, length: pasted.utf16.count))
        inserted.update(to: pasted, editedRange: NSRange(location: 4, length: 6))
        XCTAssertEqual(selected.removed(from: pasted), pasted)
        XCTAssertEqual(inserted.removed(from: pasted), "has:other task")

        // Removing the word between two added spaces keeps one between the rest.
        var spaces = AddedSpaces()
        for query in ["has:task a ", "has:task a  film"] {
            let end = try XCTUnwrap(query.range(of: query.hasSuffix("film") ? "a " : "task ")).upperBound
            spaces.add(before: end, in: query)
        }
        XCTAssertEqual(spaces.removed(from: "has:task a  film"), "has:task a film")
        XCTAssertEqual(spaces.removed(from: "has:task  film"), "has:task film")
        XCTAssertEqual(AddedSpaces().removed(from: "  has:task\tfilm  "), "  has:task\tfilm  ")
    }

    func testFocusedReaderActionKeepsSelectionAndRejectsStaleTarget() throws {
        let view = NeonInkTextView(frame: .zero)
        let href = try XCTUnwrap(TagLink.matches("#film").first).href
        view.string = "Try #film or #travel"
        let selection = NSRange(location: 4, length: 5)
        view.textStorage?.addAttribute(.link, value: href, range: selection)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(view.selectTag(backwards: false))
        var opened: [String] = []
        view.onLinkTap = { opened.append($0) }
        let action = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "Find #film" })
        XCTAssertEqual(action.handler?(), true)
        XCTAssertEqual(opened, [href])
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual((view.string as NSString).substring(with: selection), "#film")
        // The saved action does nothing once the selection is plain text or another tag.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(action.handler?(), false)
        let travel = (view.string as NSString).range(of: "#travel")
        view.textStorage?.addAttribute(.link, value: try XCTUnwrap(TagLink.matches("#travel").first).href, range: travel)
        view.setSelectedRange(travel)
        XCTAssertTrue(view.accessibilityCustomActions()?.contains { $0.name == "Find #travel" } == true)
        XCTAssertEqual(action.handler?(), false)
        XCTAssertEqual(opened, [href])
    }

    func testHoverNamesTagAndLibraryButKeepsOrdinaryAddresses() throws {
        func reader(library: String?, source: Bool = false) -> SelectableReaderView {
            SelectableReaderView(
                renderedDocument: nil, sourceText: source ? "#film" : nil, sourceRevision: nil, documentFormat: source ? .html : .markdown, isSourceMode: source,
                themeSnapshot: AppearancePreferences.default.snapshot(for: .light), findMatches: [], activeFindMatchIndex: 0,
                findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, passageSelectionController: PassageSelectionController(), tagLibrary: library,
                onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in }
            )
        }
        let coordinator = reader(library: "Northlight").makeCoordinator()
        let scroll = coordinator.makeScrollView()
        defer { coordinator.teardownObservers() }
        let view = try XCTUnwrap(scroll.documentView as? NeonInkTextView)
        let storage = try XCTUnwrap(view.textStorage)
        storage.setAttributedString(NSAttributedString(string: "#travel #été/côte #trip/north site"))
        func range(_ text: String) -> NSRange { (storage.string as NSString).range(of: text) }
        for tag in ["#travel", "#été/côte", "#trip/north"] {
            storage.addAttribute(.link, value: try XCTUnwrap(URL(string: XCTUnwrap(TagLink.matches(tag).first).href)), range: range(tag))
        }
        let address = "https://example.com/?neonink-tag=dHJhdmVs"
        storage.addAttribute(.link, value: try XCTUnwrap(URL(string: address)), range: range("site"))
        // AppKit sends link addresses through this delegate method while the setting is on.
        XCTAssertTrue(view.displaysLinkToolTips)
        XCTAssertTrue(view.delegate === coordinator)
        func hover(_ text: String) -> String? {
            let index = range(text).location
            let link = storage.attribute(.link, at: index, effectiveRange: nil) as? URL
            return view.delegate?.textView?(view, willDisplayToolTip: link?.absoluteString ?? "", forCharacterAt: index)
        }
        XCTAssertEqual(hover("#travel"), "Find #travel in Northlight")
        XCTAssertEqual(hover("#été/côte"), "Find #été/côte in Northlight")
        XCTAssertEqual(hover("#trip/north"), "Find #trip/north in Northlight")
        XCTAssertEqual(hover("site"), address)
        view.setSelectedRange(range("#travel"))
        let action = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "Find #travel in Northlight" })
        XCTAssertTrue(view.accessibilityHelp()?.contains("Control T") == true)
        // Release notes and standalone files have no library to search.
        coordinator.parent = reader(library: nil)
        XCTAssertNil(hover("#travel"))
        XCTAssertFalse(view.accessibilityCustomActions()?.contains { $0.name.hasPrefix("Find #") } == true)
        XCTAssertEqual(action.handler?(), false)
        XCTAssertEqual(hover("site"), address)
        coordinator.applyViewUpdate(reader(library: "Northlight", source: true))
        XCTAssertFalse(view.accessibilityHelp()?.contains("Control T") == true)
        XCTAssertFalse(view.selectTag(backwards: false))
        coordinator.applyViewUpdate(reader(library: "Northlight"))
        XCTAssertTrue(view.accessibilityHelp()?.contains("Control T") == true)
        XCTAssertTrue(view.accessibilityHelp()?.contains("Review") == true)
        coordinator.applyViewUpdate(reader(library: nil))
        XCTAssertFalse(view.accessibilityHelp()?.contains("Control T") == true)
    }

    func testTagNavigationSpansStyleRunsAndStopsOnlyOnce() throws {
        let view = NeonInkTextView(frame: .zero)
        let label = "#design-日本語"
        view.string = label + " #film"
        let storage = try XCTUnwrap(view.textStorage)
        let first = (view.string as NSString).range(of: label)
        let second = (view.string as NSString).range(of: "#film")
        storage.addAttribute(.link, value: try XCTUnwrap(TagLink.matches(label).first).href, range: first)
        storage.addAttribute(.link, value: try XCTUnwrap(TagLink.matches("#film").first).href, range: second)
        storage.addAttribute(.foregroundColor, value: NSColor.systemPink, range: (view.string as NSString).range(of: "日本語"))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(view.selectTag(backwards: false))
        XCTAssertEqual(view.selectedRange(), first)
        XCTAssertTrue(view.selectTag(backwards: false))
        XCTAssertEqual(view.selectedRange(), second)
        XCTAssertTrue(view.selectTag(backwards: true))
        XCTAssertEqual(view.selectedRange(), first)
    }

    func testReaderOpensTagInOriginatingLibraryWithoutChangingDocument() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        func makeLibrary(_ name: String) throws -> LibraryRecord {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return LibraryRecord(displayName: name, rootPath: folder.path)
        }
        // The note is in the second library, so opening its tag in the first would show.
        let library = try makeLibrary("Studio")
        store.libraries = [try makeLibrary("Field Notes"), library]
        let id = DocumentID(libraryID: library.id, relativePath: "Daybreak.md")
        store.currentDocumentID = id
        let link = try XCTUnwrap(TagLink.matches("#travel/iceland").first)
        store.replaceSearchQuery("longer than the next term", scope: .allLibraries, selectAll: true)
        let previous = store.queryFocusRequest
        store.handleLinkTap(rawHref: link.href)
        XCTAssertNotEqual(store.queryFocusRequest, previous)
        XCTAssertFalse(store.selectTransferredQuery)
        XCTAssertEqual(store.searchQuery, "tag:travel/iceland")
        XCTAssertTrue(store.isSearchSelected)
        XCTAssertEqual(store.searchScope, .library(library.id))
        XCTAssertEqual(store.currentDocumentID, id)
    }

    func testTagSuggestionsGuidanceAndLiteralEscapeAlignment() throws {
        XCTAssertEqual(
            TagSuggestions.hashSearchHint,
            "Also finds tags in note properties and tags under this one."
        )

        let bare = try XCTUnwrap(TagInput("tag:"))
        let bareGuidance = TagSuggestions.guidance(for: bare, hasMatches: false)
        XCTAssertEqual(bareGuidance.heading, "Try tag:travel")
        XCTAssertEqual(bareGuidance.example, "Find notes tagged #travel, including #travel/iceland.")
        XCTAssertEqual(TagSuggestions.literalTitle(bare), "Find “tag:” as text")
        XCTAssertEqual(TagSuggestions.literalHint(bare), "Control Return searches for tag: as text")
        XCTAssertEqual(
            FullTextSearchView.queryAccessibilityHint(completing: true, input: bare, hasChoices: false),
            "Try tag:travel to find a tag. Control Return searches for tag: as text."
        )

        let negative = try XCTUnwrap(TagInput("-tag:"))
        let negativeGuidance = TagSuggestions.guidance(for: negative, hasMatches: false)
        XCTAssertEqual(negativeGuidance.heading, "Try -tag:archived")
        XCTAssertEqual(negativeGuidance.example, "Exclude notes tagged #archived, including nested tags.")
        XCTAssertEqual(TagSuggestions.literalTitle(negative), "Find “-tag:” as text")
        XCTAssertEqual(
            FullTextSearchView.queryAccessibilityHint(completing: true, input: negative, hasChoices: false),
            "Try -tag:archived to exclude a tag. Control Return searches for -tag: as text."
        )

        let missing = try XCTUnwrap(TagInput("tag:unknown"))
        let missingGuidance = TagSuggestions.guidance(for: missing, hasMatches: false)
        XCTAssertEqual(missingGuidance.heading, "No tags match “unknown”")
        XCTAssertEqual(missingGuidance.example, "Try tag:travel to find notes tagged #travel, including #travel/iceland.")
        XCTAssertEqual(TagSuggestions.literalTitle(missing), "Find “tag:unknown” as text")

        let nestedMissing = try XCTUnwrap(TagInput("tag:travel/"))
        let nestedGuidance = TagSuggestions.guidance(for: nestedMissing, hasMatches: false)
        XCTAssertEqual(nestedGuidance.heading, "No nested tags under #travel")

        let withMatches = TagSuggestions.guidance(for: bare, hasMatches: true)
        XCTAssertEqual(withMatches.heading, "Choose a tag")
        XCTAssertNil(withMatches.example)
        XCTAssertEqual(
            FullTextSearchView.queryAccessibilityHint(completing: true, input: bare, hasChoices: true),
            "Use the arrow keys and Return to insert a tag. Control Return searches for tag: as text."
        )
    }
}
