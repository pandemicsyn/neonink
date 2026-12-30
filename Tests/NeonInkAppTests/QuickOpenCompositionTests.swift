@testable import NeonInk
import XCTest

@MainActor
final class QuickOpenCompositionTests: XCTestCase {
    func testSelectedTasksKeepContinuationsAndReplacementBoundaries() async throws {
        let command = SavedCommand(format: .checklist)
        let text = "- [x] Book ferry\n  before Friday\n- [ ] Pack"
        let expected = "- [x] Book ferry before Friday\n- [ ] Pack"
        XCTAssertEqual(QuickOpenChecklist.render(text), expected)
        XCTAssertEqual(command.localResult(text), expected)
        let run = try await command.runLocally(text: text, checklistText: text)
        XCTAssertEqual(run, expected)

        let nested = "\r\n    - Pack\r\n      - [X] Book ferry\r\n        before Friday\r\n    - Leave  \r\n"
        let replacement = "\r\n    - [ ] Pack\r\n      - [X] Book ferry before Friday\r\n    - [ ] Leave  \r\n"
        let result = try await command.runLocally(text: nested, checklistText: nested)
        XCTAssertEqual(result, replacement)
        XCTAssertEqual(command.localResult(nested), "- [ ] Pack\r\n  - [X] Book ferry before Friday\r\n- [ ] Leave")
        XCTAssertEqual(QuickOpenChecklist.render("Book ferry\nbefore Friday"), "- [ ] Book ferry\n- [ ] before Friday")
        XCTAssertEqual(QuickOpenChecklist.render("☑ Book ferry\n  before Friday\n☐ Pack"), expected)
        XCTAssertEqual(QuickOpenChecklist.render("- [x] Check tide\r\n2) Pack lens\n\n+ Buy a map"),
                       "- [x] Check tide\n- [ ] Pack lens\n- [ ] Buy a map")
    }

    func testWholeNotePropertiesDependOnFormatAndFinalDestination() async throws {
        let properties = "---\r\ntags: [trip]\r\n---\r\n"
        let text = properties + "Book ferry"
        let quote = SavedCommand(input: .note, format: .quote)
        XCTAssertEqual(quote.localResult(text), "> Book ferry")
        XCTAssertEqual(quote.localResult(properties), "")
        let quoted = try await quote.runLocally(text: text, checklistText: text)
        XCTAssertEqual(quoted, quote.localResult(text))
        XCTAssertEqual(SavedCommand(format: .quote).localResult(text), "> ---\n> tags: [trip]\n> ---\n> Book ferry")
        let command = SavedCommand(input: .note, includeSource: true, tag: "trip", destination: .current)
        let result = try await command.runLocally(text: text, checklistText: text)
        XCTAssertEqual(result, text)
        XCTAssertEqual(command.decorated(result, sourceLink: nil, appending: true), "Book ferry\n\n#trip")
        XCTAssertEqual(command.decorated(result, sourceLink: nil), text + "\n\n#trip")
        XCTAssertEqual(command.decorated(properties, sourceLink: "Source", appending: true), "")
        XCTAssertEqual(command.decorated(properties, sourceLink: nil), properties + "\n\n#trip")
        let rewrite = SavedCommand(input: .note, format: .rewrite)
        XCTAssertEqual(rewrite.decorated(properties + "Short", sourceLink: nil, appending: true), "Short")
        XCTAssertEqual(rewrite.decorated(properties + "Short", sourceLink: nil), properties + "Short")
        XCTAssertEqual(rewrite.decorated("---\nHeading\n---\nText", sourceLink: nil, appending: true), "---\nHeading\n---\nText")
    }

    func testCheckboxIsNotPartOfSuggestedName() {
        for marker in ["- [ ]", "1. [x]", "* [X]", "2) [ ]"] {
            XCTAssertEqual(NoteBuffer.suggestion(marker + " Buy milk"), "Buy milk")
        }
        XCTAssertEqual(NoteBuffer.suggestion("- [x](URL)"), "[x](URL)")
        XCTAssertEqual(NoteBuffer.suggestion("# [x] Label"), "[x] Label")
    }

    func testOneOffInstructionsAreIndependent() {
        var instructions = QuickOpenInstructions()
        instructions[.rewrite] = "Keep the dates."
        XCTAssertEqual(instructions[.meeting], QuickOpenFormat.meeting.instruction)
        instructions[.meeting] = ""
        XCTAssertEqual(instructions[.checklist], "")
        XCTAssertEqual(instructions[.rewrite], "Keep the dates.")
        XCTAssertEqual(instructions[.meeting], "")
    }

    func testEditorOnlySavesOptionsForActiveInput() throws {
        let original = SavedCommand(name: "Trip", format: .rewrite, instructions: "Keep dates.", includeSource: true,
                                    includeDate: true, tag: "trip", destination: .current)
        var draft = original
        var options = SavedCommandOptionsMemory()
        for input in [SavedCommandInput.feedback, .reading] {
            options.changeInput(input, in: &draft)
            let saved = try draft.validated(against: [])
            XCTAssertEqual(saved.destination, .privateDraft)
            XCTAssertFalse(saved.includeSource || saved.includeDate)
            XCTAssertEqual(saved.tag, "")
            XCTAssertEqual(saved.instructions, "")
            options.changeInput(.selection, in: &draft)
            XCTAssertEqual(draft, original)
        }
        options.changeInput(.feedback, in: &draft)
        options.changeFormat(.followUp, in: &draft)
        draft.instructions = "Compare times."
        options.changeInput(.reading, in: &draft)
        options.changeInput(.feedback, in: &draft)
        XCTAssertEqual(draft.format, .followUp)
        XCTAssertEqual(draft.instructions, "Compare times.")
        options.changeInput(.dictation, in: &draft)
        XCTAssertFalse(try draft.validated(against: []).includeSource)
        XCTAssertEqual(draft.instructions, original.instructions)
        options.changeInput(.selection, in: &draft)
        XCTAssertEqual(draft, original)
    }

    func testDictationCanLeaveAChangedNoteWithoutClearingItsProtection() {
        let input = QuickOpenMaterial.Input.dictation("Pack boots")
        XCTAssertTrue(input.requiresSource(for: .current))
        XCTAssertFalse(input.requiresSource(for: .newNote))
        XCTAssertFalse(input.requiresSource(for: .privateDraft))
        XCTAssertFalse(input.requiresSource(for: .clipboard))
        XCTAssertTrue(input.requiresSource(for: .current))
    }
}
