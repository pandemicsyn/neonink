import AppKit
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class SavedCommandTests: XCTestCase, HTMLPassageWaitSupport {
    private func stateURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("state.json")
    }

    func testBuiltInInstructionsStaySeparateFromEditorSummaries() throws {
        for format in SavedCommandFormat.allCases where format.requiresModel && format != .rewrite {
            let summary = try XCTUnwrap(format.instructionSummary)
            let prompt = try XCTUnwrap(format.prompt)
            XCTAssertNotEqual(summary, prompt)
            let command = SavedCommand(name: "Example", format: format, instructions: "Keep it short.")
            XCTAssertEqual(command.modelInstruction, prompt + "\nKeep it short.")
        }
    }

    func testExamplesAreFreshRecipesAndRoundTripWithoutRunData() throws {
        let url = try stateURL()
        let store = SavedCommandStore(stateURL: url)
        let recipes = SavedCommand.examples
        XCTAssertEqual(recipes.count, 8)
        XCTAssertEqual(Set(recipes.map(\.name)).count, 8)
        XCTAssertTrue(Set(recipes.map(\.id)).isDisjoint(with: SavedCommand.examples.map(\.id)))
        for command in recipes {
            if case .chosen = command.destination { XCTFail("Example pins a note") }
            XCTAssertNil(command.shortcut)
            try store.save(command)
        }
        XCTAssertEqual(SavedCommandStore(stateURL: url).commands, recipes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        let archive = try String(contentsOf: url.deletingLastPathComponent().appendingPathComponent("saved-commands.json"), encoding: .utf8)
        for field in ["transcript", "answer", "credentials", "audio", "history", "apiKey", "rootPath"] {
            XCTAssertFalse(archive.contains("\"\(field)\""))
        }
    }

    func testRenameDuplicateDeleteAndConflicts() throws {
        let url = try stateURL()
        let store = SavedCommandStore(stateURL: url)
        var first = try store.save(SavedCommand(name: "  My notes ", shortcut: .one))
        XCTAssertEqual(first.name, "My notes")
        XCTAssertThrowsError(try store.save(SavedCommand(name: "my   NOTES")))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Other", shortcut: .one)))
        first.name = "Changed"
        try store.save(first)
        XCTAssertEqual(store.commands, [first])
        let copy = try store.duplicate(id: first.id)
        let second = try store.duplicate(id: first.id)
        XCTAssertNil(copy.shortcut)
        XCTAssertNotEqual(copy.id, first.id)
        XCTAssertNotEqual(copy.name, second.name)
        try store.delete(id: first.id)
        XCTAssertEqual(SavedCommandStore(stateURL: url).commands, [copy, second])
    }

    func testUnreadableAndUnknownVersionsCannotBeOverwritten() throws {
        let url = try stateURL()
        let file = url.deletingLastPathComponent().appendingPathComponent("saved-commands.json")
        let recipe = SavedCommand(name: "Clip")
        let json = String(decoding: try JSONEncoder().encode(recipe), as: UTF8.self)
        for body in ["{", #"{"version":2,"commands":[]}"#, "{\"version\":1,\"commands\":[\(json),\(json)]}"] {
            try Data(body.utf8).write(to: file)
            let store = SavedCommandStore(stateURL: url)
            XCTAssertNotNil(store.loadError)
            let message = try XCTUnwrap(store.loadError)
            XCTAssertFalse(message.contains("Reload"))
            XCTAssertFalse(message.contains("Try Again"))
            XCTAssertTrue(store.commands.isEmpty)
            XCTAssertThrowsError(try store.save(recipe))
            XCTAssertEqual(try Data(contentsOf: file), Data(body.utf8))
        }
    }

    func testMalformedEntryLeavesUnambiguousCommandsAvailableWithoutRewritingArchive() throws {
        let url = try stateURL()
        let file = url.deletingLastPathComponent().appendingPathComponent("saved-commands.json")
        let clip = SavedCommand(name: "Clip", shortcut: .one)
        let json = String(decoding: try JSONEncoder().encode(clip), as: UTF8.self)
        let invalid = String(decoding: try JSONEncoder().encode(SavedCommand(name: "")), as: UTF8.self)
        let store = SavedCommandStore(stateURL: url)
        for item in ["null", "{}", invalid] {
            let data = Data("{\"version\":1,\"commands\":[\(item),\(json)]}".utf8)
            try data.write(to: file)
            store.reload()
            XCTAssertTrue(try XCTUnwrap(store.loadError).contains("Reload"))
            XCTAssertEqual(store.commands, [clip])
            XCTAssertThrowsError(try store.delete(id: clip.id))
            XCTAssertThrowsError(try store.save(SavedCommand(name: "Other")))
            XCTAssertEqual(try Data(contentsOf: file), data)
        }
        try FileManager.default.removeItem(at: file)
        store.reload()
        XCTAssertNil(store.loadError)
        XCTAssertEqual(try store.save(clip), clip)
    }

    func testStaleWriterRetainsLastGoodStateUntilReload() throws {
        let url = try stateURL()
        let first = SavedCommandStore(stateURL: url)
        let recipe = try first.save(SavedCommand(name: "Clip"))
        let second = SavedCommandStore(stateURL: url)
        try second.delete(id: recipe.id)
        XCTAssertThrowsError(try first.duplicate(id: recipe.id))
        XCTAssertEqual(first.commands, [recipe])
        first.reload()
        XCTAssertTrue(first.commands.isEmpty)
    }

    func testValidationRejectsHiddenStepsAndInvalidPaths() throws {
        let store = try SavedCommandStore(stateURL: stateURL())
        XCTAssertThrowsError(try store.save(SavedCommand(name: " ")))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Clip", instructions: "Unused")))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Review", format: .followUp)))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Feedback", input: .feedback, destination: .clipboard)))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Reading", input: .reading, format: .reading, includeSource: true)))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Recap", format: .recap, instructions: String(repeating: "é", count: 2000))))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Tag", tag: "two words")))
        for path in ["../Other.md", "/Other.md", "a/./Other.md", "test.html", "a//Other.md"] {
            let id = DocumentID(libraryID: UUID(), relativePath: path)
            let destination = SavedCommandDestination.chosen(id, root: .init(systemNumber: 1, fileNumber: 2), fileNumber: 3)
            XCTAssertThrowsError(try store.save(SavedCommand(name: "Pin", destination: destination)))
        }
        XCTAssertEqual(try store.save(SavedCommand(name: "Tag", tag: "#projects/travel")).tag, "projects/travel")
        XCTAssertFalse(try store.save(SavedCommand(name: "Memo", input: .dictation, includeSource: true)).includeSource)
    }

    func testShortcutRequiresExactChordAndFreshKeyDown() throws {
        let store = try SavedCommandStore(stateURL: stateURL())
        let recipe = try store.save(SavedCommand(name: "Clip", shortcut: .one))
        func key(_ flags: NSEvent.ModifierFlags, repeating: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: "1", charactersIgnoringModifiers: "1",
                                           isARepeat: repeating, keyCode: 18))
        }
        XCTAssertEqual(try store.command(for: key([.control, .command])), recipe)
        XCTAssertNil(try store.command(for: key([.control, .command], repeating: true)))
        for flags: NSEvent.ModifierFlags in [[.command], [.control, .option], [.control, .option, .command], [.control, .shift, .command]] {
            XCTAssertNil(try store.command(for: key(flags)))
        }
    }

    func testLocalFormattingKeepsTaskOwnershipAndUsesFreshInput() throws {
        let clip = SavedCommand(format: .quote, includeSource: true, tag: "research")
        XCTAssertEqual(clip.localResult("One\r\n\r\nTwo"), "> One\n>\n> Two")
        XCTAssertEqual(clip.localResult("New"), "> New")
        XCTAssertEqual(clip.localResult("New\r\n"), "> New")
        XCTAssertEqual(clip.decorated("> New", sourceLink: "[Note](doc.md)"), "> New\n\n[Note](doc.md) · #research")
        let tasks = SavedCommand(format: .openTasks)
        let source = "---\ntitle: Example\n---\n- [ ] Write\n  - [ ] Send\n- [X] Done\n\n```\n- [ ] Sample\n```\n"
        XCTAssertEqual(tasks.localResult(source), "- Write\n- Send")
        XCTAssertEqual(tasks.localResult("- [x] Finished"), "")
        XCTAssertEqual(clip.decorated("", sourceLink: "Note"), "")
        let checklist = SavedCommand(format: .checklist)
        XCTAssertEqual(checklist.localResult("1. One\n\n* Two\n- [x] Done"), "- [ ] One\n- [ ] Two\n- [x] Done")
        let review = SavedCommand(format: .review, instructions: "Check the dates.")
        XCTAssertNil(review.localResult("Private input"))
        XCTAssertTrue(try XCTUnwrap(review.modelInstruction).hasSuffix("Check the dates."))
    }

    func testSelectedOpenTasksRecognizeRenderedAndIndentedLists() {
        let tasks = SavedCommand(input: .selection, format: .openTasks)
        XCTAssertEqual(tasks.localResult("Pack\n☐ Lens\n☑ Cap\n• Camera"), "- Lens")
        XCTAssertEqual(tasks.localResult("☐ Lens\n• Camera\n☐ Film"), "- Lens\n- Film")
        XCTAssertEqual(tasks.localResult("    - [ ] Lens\n        - [x] Cap\n    - Camera"), "- Lens")
        XCTAssertEqual(tasks.localResult("Example\n\n    - [ ] Code\n\n~~~\n☐ Sample\n~~~"), "")
        XCTAssertEqual(SavedCommand(input: .note, format: .openTasks).localResult("    - [ ] Code"), "")
    }

    func testWholeNoteChecklistKeepsQuotedTaskStateAndIndentation() {
        let checklist = SavedCommand(input: .note, format: .checklist)
        XCTAssertEqual(checklist.localResult("> - [x] Book ferry\n>   before Friday\n>\n> - [ ] Pack"),
                       "- [x] Book ferry before Friday\n- [ ] Pack")
        XCTAssertEqual(checklist.localResult("> > - Pack\n> >     - [x] Lens\n> >\n> > - Camera"),
                       "- [ ] Pack\n    - [x] Lens\n- [ ] Camera")
    }

    func testOpenTasksKeepWrappedLinesAndLeaveNestedItemsSeparate() {
        let tasks = SavedCommand(input: .note, format: .openTasks)
        let source = """
        ---
        plan: |
          - [ ] Property
        ---
        - [ ] Book the ferry
          before *Friday*
        and check the tide
          - [x] Compare times
          - [ ] Pack the lens
            and its cap

          A separate note.
        - [x] Done
          - [ ] Still open

        > - [ ] Quoted task
        >   wraps here

        1. [ ] Last
           ```
           - [ ] Sample
           ```
        """
        let expected = """
        - Book the ferry
          before *Friday*
          and check the tide
        - Pack the lens
          and its cap
        - Still open
        - Quoted task
          wraps here
        - Last
        """
        XCTAssertEqual(tasks.localResult(source), expected)
        XCTAssertEqual(tasks.localResult(source.replacingOccurrences(of: "\n", with: "\r\n")), expected)
        // Separators that aren't Markdown line endings must not shift the source lines.
        XCTAssertEqual(tasks.localResult("One\u{2028}Two\u{0C}\n\n- [ ] Three\n  four"), "- Three\n  four")
    }

    func testWholeNoteChecklistSkipsStructureAndKeepsNesting() {
        let source = """
        ---
        title: Trip
        ---
        # Packing

        - Camera
            - [x] Lens
          - [ ] Cap

        Clothes
        -------
        1. Coat

        ```swift
        let sample = 1

        ```
        ***
        ~~~
        - Example
        ~~~
        Walk
        """
        XCTAssertEqual(SavedCommand(input: .note, format: .checklist).localResult(source),
                       "- [ ] Camera\n    - [x] Lens\n  - [ ] Cap\n- [ ] Coat\n- [ ] Walk")
        let unclosed = SavedCommand(input: .note, format: .checklist)
        XCTAssertEqual(unclosed.localResult("- One\n- ```\n  code\n\nNext"), "- [ ] One\n- [ ] Next")
        XCTAssertEqual(unclosed.localResult("> ```\n> code\nNext"), "- [ ] Next")
        XCTAssertEqual(unclosed.localResult("One\n```\ncode"), "- [ ] One")
        XCTAssertEqual(unclosed.localResult("# Only a title"), "")
        XCTAssertEqual(unclosed.localResult("Heading\n=======\nFirst item\nSecond item"), "- [ ] First item\n- [ ] Second item")
        XCTAssertEqual(unclosed.localResult("- [ ] Send the draft\n  before lunch\n  - [x] Check\n    the links"),
                       "- [ ] Send the draft before lunch\n  - [x] Check the links")
        // A selection can start inside a list, so its indentation isn't code.
        XCTAssertEqual(SavedCommand(format: .checklist).localResult("    - Lens\n        - [x] Cap\n"), "- [ ] Lens\n    - [x] Cap")
    }

    func testRewriteUsesTheExactSavedInstruction() throws {
        let store = try SavedCommandStore(stateURL: stateURL())
        let standard = try store.save(SavedCommand(name: "Shorten", format: .rewrite, instructions: " \n"))
        XCTAssertEqual(standard.modelInstruction, QuickOpenFormat.rewrite.instruction)
        XCTAssertNil(standard.localResult("Private"))
        let words = "  Make this formal.\n\nKeep the dates.\n"
        let custom = try store.save(SavedCommand(name: "Formal", format: .rewrite, instructions: words))
        XCTAssertEqual(custom.modelInstruction, words)
        store.reload()
        XCTAssertEqual(store.commands.last?.modelInstruction, words)
        let longest = String(repeating: "é", count: 2000)
        XCTAssertEqual(try store.save(SavedCommand(name: "Long", format: .rewrite, instructions: longest)).modelInstruction, longest)
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Too long", format: .rewrite, instructions: longest + "!")))
        XCTAssertThrowsError(try store.save(SavedCommand(name: "Hidden", format: .rewrite, instructions: "a\0b")))
        for input in [SavedCommandInput.selection, .note, .dictation] { XCTAssertTrue(input.formats.contains(.rewrite)) }
        for input in [SavedCommandInput.feedback, .reading] { XCTAssertFalse(input.formats.contains(.rewrite)) }
    }

    func testOverlongCommandKeepsTheListButCannotBeSavedOrRun() throws {
        let url = try stateURL()
        let file = url.deletingLastPathComponent().appendingPathComponent("saved-commands.json")
        let long = SavedCommand(name: "Recap", format: .recap, instructions: String(repeating: "a", count: 3990), shortcut: .two)
        let clip = SavedCommand(name: "Clip")
        func archive(_ commands: [SavedCommand]) throws -> Data {
            Data((#"{"version":1,"commands":"# + String(decoding: try JSONEncoder().encode(commands), as: UTF8.self) + "}").utf8)
        }
        try archive([long, clip]).write(to: file)
        let store = SavedCommandStore(stateURL: url)
        XCTAssertNil(store.loadError)
        XCTAssertEqual(store.commands, [long, clip])
        XCTAssertNotNil(store.commands[0].runIssue)
        XCTAssertNil(clip.runIssue)
        XCTAssertThrowsError(try store.save(long))
        // Other changes leave the long instructions intact.
        try store.delete(id: clip.id)
        XCTAssertEqual(SavedCommandStore(stateURL: url).commands, [long])
        var fixed = long
        fixed.instructions = "Shorter"
        XCTAssertNil(try store.save(fixed).runIssue)
        // Conflicts and other invalid fields still protect the whole file.
        for invalid in [[clip, SavedCommand(name: "CLIP")],
                        [long, SavedCommand(name: "Two", shortcut: .two)]] {
            let data = try archive(invalid)
            try data.write(to: file)
            store.reload()
            XCTAssertNotNil(store.loadError)
            let message = try XCTUnwrap(store.loadError)
            XCTAssertFalse(message.contains("Reload"))
            XCTAssertFalse(message.contains("Try Again"))
            XCTAssertTrue(store.commands.isEmpty)
            XCTAssertThrowsError(try store.save(clip))
            XCTAssertEqual(try Data(contentsOf: file), data)
        }
    }

    func testEditorSaveDetectsChangesAndDeletionUntilRebased() throws {
        let store = try SavedCommandStore(stateURL: stateURL())
        let original = try store.save(SavedCommand(name: "Clip"))
        var draft = original
        draft.name = "Mine"
        func save(_ base: SavedCommand?) throws -> SavedCommand {
            try store.save(draft, replacing: base, savedDestination: base?.destination, running: false) { _ in true }
        }
        var other = original
        other.tag = "research"
        try store.save(other)
        XCTAssertThrowsError(try save(original)) { XCTAssertEqual(($0 as? SavedCommandError)?.needsReload, true) }
        XCTAssertEqual(store.commands, [other])
        try store.delete(id: original.id)
        XCTAssertThrowsError(try save(original)) { XCTAssertEqual(($0 as? SavedCommandError)?.needsReload, true) }
        XCTAssertTrue(store.commands.isEmpty)
        XCTAssertEqual(try save(nil), draft)
        XCTAssertEqual(store.commands, [draft])
    }

    func testUnchangedPinCanBeEditedOfflineButNotRunOrReplaced() throws {
        let store = try SavedCommandStore(stateURL: stateURL())
        func pin(_ file: UInt64) -> SavedCommandDestination {
            .chosen(DocumentID(libraryID: UUID(), relativePath: "Log.md"), root: .init(systemNumber: 1, fileNumber: 2), fileNumber: file)
        }
        let original = try store.save(SavedCommand(name: "Log", destination: pin(3)))
        var draft = original
        draft.name = "Journal"
        func save(_ base: SavedCommand?, running: Bool = false) throws -> SavedCommand {
            try store.save(draft, replacing: base, savedDestination: base?.destination, running: running) {
                if case .chosen = $0 { false } else { true }
            }
        }
        XCTAssertThrowsError(try save(original, running: true))
        XCTAssertEqual(store.commands, [original])
        let renamed = try save(original)
        XCTAssertEqual(renamed.name, "Journal")
        draft.destination = pin(4)
        XCTAssertThrowsError(try save(renamed))
        XCTAssertEqual(store.commands, [renamed])
        draft.destination = .clipboard
        XCTAssertEqual(try save(renamed, running: true).destination, .clipboard)
        draft = SavedCommand(name: "New", destination: pin(5))
        XCTAssertThrowsError(try save(nil))
    }

    func testShortcutFallsBackToPhysicalDigitKeys() throws {
        let codes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
        for (shortcut, code) in zip(SavedCommandShortcut.allCases, codes) {
            XCTAssertEqual(SavedCommandShortcut(event: try makeKeyEvent(keyCode: code, characters: "&", modifiers: [.control, .command])), shortcut)
        }
        // The layout's own digit wins over its position.
        XCTAssertEqual(SavedCommandShortcut(event: try makeKeyEvent(keyCode: 18, characters: "7", modifiers: [.control, .command])), .seven)
        XCTAssertNil(SavedCommandShortcut(event: try makeKeyEvent(keyCode: 18, characters: "0", modifiers: [.control, .command])))
        XCTAssertNil(SavedCommandShortcut(event: try makeKeyEvent(keyCode: 29, characters: "à", modifiers: [.control, .command])))
        XCTAssertNil(SavedCommandShortcut(event: try makeKeyEvent(keyCode: 18, characters: "&", modifiers: [.command])))
    }

    func testListOpensSelectedExampleAndRunsSelectedCommandFromKeyboard() async throws {
        let url = try stateURL()
        let store = SavedCommandStore(stateURL: url)
        let app = AppStore(persistence: PersistenceStore(fileURL: url), autoLaunchRestore: false)
        defer { app.shutdownMonitoring() }
        var ran: [SavedCommand] = []
        func window() -> NSWindow {
            hiddenWindow(SavedCommandsView(store: store, app: app, colors: app.activeColors, cancel: {}, run: { ran.append($0) }),
                         size: CGSize(width: 380, height: 340))
        }
        func field(_ window: NSWindow, matching value: String? = nil, excluding previous: NSTextField? = nil) -> NSTextField? {
            var views = [window.contentView].compactMap(\.self)
            while let view = views.popLast() {
                if let field = view as? NSTextField, field.isEditable, field !== previous,
                   value == nil || field.stringValue == value { return field }
                views += view.subviews
            }
            return nil
        }
        func focus(_ window: NSWindow) async throws {
            let ready = await waitUntil { window.contentView?.layoutSubtreeIfNeeded(); return field(window) != nil }
            XCTAssertTrue(ready)
            XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(field(window))))
        }
        let down = try makeKeyEvent(keyCode: 125, characters: "\u{F701}", modifiers: [.function, .numericPad])
        let examples = window()
        defer { examples.close() }
        try await focus(examples)
        examples.sendEvent(down)
        await Task.yield()
        examples.sendEvent(try makeKeyEvent(keyCode: 36, characters: "\r"))
        let opened = await waitUntil {
            examples.contentView?.layoutSubtreeIfNeeded()
            return field(examples, matching: SavedCommand.examples[1].name) != nil
        }
        XCTAssertTrue(opened)
        XCTAssertTrue(store.commands.isEmpty)

        try store.save(SavedCommand(name: "First"))
        let second = try store.save(SavedCommand(name: "Second"))
        let list = window()
        defer { list.close() }
        try await focus(list)
        list.sendEvent(down)
        let started = await waitUntil {
            list.contentView?.layoutSubtreeIfNeeded()
            if ran.isEmpty, let key = try? self.makeKeyEvent(keyCode: 36, characters: "\r", modifiers: .command) {
                _ = list.performKeyEquivalent(with: key)
            }
            return !ran.isEmpty
        }
        XCTAssertTrue(started)
        XCTAssertEqual(ran, [second])

        // Change the filter without remounting the field. Return immediately
        // afterwards must edit the new match, without running anything else.
        let search = try XCTUnwrap(field(list))
        let editor = try XCTUnwrap(list.firstResponder as? NSTextView)
        editor.insertText("First", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(editor.string, "First")
        list.sendEvent(try makeKeyEvent(keyCode: 36, characters: "\r"))
        let edited = await waitUntil {
            list.contentView?.layoutSubtreeIfNeeded()
            return field(list, matching: "First", excluding: search) != nil
        }
        XCTAssertTrue(edited)
        XCTAssertEqual(ran, [second])
    }

    func testReadingUsesCustomThemeAndFallsBackIfDeleted() throws {
        var theme = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper"))
        theme.id = UUID().uuidString
        let setup = SavedReadingSetup(themeID: theme.id)
        XCTAssertEqual(setup.resolvedTheme(customThemes: [theme]), theme)
        XCTAssertEqual(setup.resolvedTheme(customThemes: []).id, "parchment")
    }

    func testDestinationSelectionStaysOnTheSameNoteAcrossScans() async throws {
        let url = try stateURL()
        let root = url.deletingLastPathComponent().appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in ["Ideas.md", "Log.md", "Tasks.md"] {
            _ = try writeUTF8("Note", to: name, in: root)
        }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let app = AppStore(persistence: PersistenceStore(fileURL: url), autoLaunchRestore: false)
        defer { app.shutdownMonitoring() }
        app.libraries = [library]
        let original = try await reconcileLibrary(library, into: app)
        let log = DocumentID(libraryID: library.id, relativePath: "Log.md")
        let expected = try XCTUnwrap(app.savedCommandDestination(for: log))
        var chosen: [SavedCommandDestination] = []
        let window = hiddenWindow(SavedDestinationPicker(app: app, colors: app.activeColors, cancel: {}, choose: { chosen.append($0) }),
                                  size: CGSize(width: 380, height: 340))
        defer { window.close() }
        let rootView = try XCTUnwrap(window.contentView)
        let field = try XCTUnwrap(subviews(of: SavedCommandSearchField.Field.self, in: rootView).first)
        let ready = await waitUntil { rootView.layoutSubtreeIfNeeded(); return field.currentEditor() != nil }
        XCTAssertTrue(ready)
        field.owner?.move(1)
        _ = try writeUTF8("Note", to: "Archive.md", in: root)
        let next = try await reconcileLibrary(library, into: app, previousSnapshot: original)
        rootView.layoutSubtreeIfNeeded()
        field.owner?.submit()
        XCTAssertEqual(chosen, [expected])

        try FileManager.default.removeItem(at: root.appendingPathComponent("Log.md"))
        _ = try await reconcileLibrary(library, into: app, previousSnapshot: next)
        rootView.layoutSubtreeIfNeeded()
        field.owner?.submit()
        XCTAssertEqual(chosen, [expected], "Never choose the note that took its place.")
    }

    func testPinnedDestinationRejectsReplacementEvenAfterRescan() async throws {
        let url = try stateURL()
        let root = url.deletingLastPathComponent().appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let note = root.appendingPathComponent("Log.md")
        try "One".write(to: note, atomically: true, encoding: .utf8)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let app = AppStore(persistence: PersistenceStore(fileURL: url), autoLaunchRestore: false)
        app.libraries = [library]
        let scanner = LibrarySnapshotScanner()
        app.latestSnapshotsByLibrary[library.id] = try await scanner.scanSnapshot(for: library).get()
        let id = DocumentID(libraryID: library.id, relativePath: "Log.md")
        let pin = try XCTUnwrap(app.savedCommandDestination(for: id))
        XCTAssertTrue(app.matchesSavedDestination(pin))
        app.offlineLibraryIDs.insert(library.id)
        XCTAssertFalse(app.matchesSavedDestination(pin))
        app.offlineLibraryIDs.remove(library.id)
        app.libraries[0].exclusions.append("Log.md")
        XCTAssertFalse(app.matchesSavedDestination(pin))
        app.libraries = [library]
        XCTAssertTrue(app.matchesSavedDestination(pin))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(pin), as: UTF8.self).contains("Notes"))
        try FileManager.default.moveItem(at: note, to: root.appendingPathComponent("Old.md"))
        try "One".write(to: note, atomically: true, encoding: .utf8)
        XCTAssertFalse(app.matchesSavedDestination(pin))
        app.latestSnapshotsByLibrary[library.id] = try await scanner.scanSnapshot(for: library).get()
        XCTAssertFalse(app.matchesSavedDestination(pin))
        let replacement = try XCTUnwrap(app.savedCommandDestination(for: id))
        let commands = SavedCommandStore(stateURL: url)
        let original = try commands.save(SavedCommand(name: "Log", destination: pin))
        var draft = original
        draft.destination = replacement
        try commands.save(draft, replacing: original, savedDestination: pin, running: false,
                          destinationMatches: app.matchesSavedDestination)
        XCTAssertEqual(SavedCommandStore(stateURL: url).commands, [draft])
        let otherID = DocumentID(libraryID: library.id, relativePath: "Old.md")
        let other = try XCTUnwrap(app.savedCommandDestination(for: otherID))
        var changed = draft
        changed.destination = other
        try commands.save(changed, replacing: draft, savedDestination: replacement, running: true,
                          destinationMatches: app.matchesSavedDestination)
        XCTAssertEqual(SavedCommandStore(stateURL: url).commands, [changed])
        // Move the same file into a different root at the registered path.
        let moved = root.deletingLastPathComponent().appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: moved.appendingPathComponent("Log.md"), to: note)
        XCTAssertFalse(app.matchesSavedDestination(replacement))
        var reconnected = library
        reconnected.rootIdentity = LibraryRootIdentity.capture(at: root)
        app.libraries = [reconnected]
        app.latestSnapshotsByLibrary[library.id] = try await scanner.scanSnapshot(for: reconnected).get()
        XCTAssertFalse(app.matchesSavedDestination(replacement))
        XCTAssertNotNil(app.savedCommandDestination(for: id))
    }
}
