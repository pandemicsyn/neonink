import AppKit
import NeonInkCore
import SwiftUI

enum SavedCommandInput: String, CaseIterable, Codable, Sendable {
    case selection, note, dictation, feedback, reading, question

    var label: String {
        switch self {
        case .selection: "Selected text"
        case .note: "Current note"
        case .dictation: "New dictation"
        case .feedback: "Shared comment"
        case .reading: "Reading session"
        case .question: "New question"
        }
    }

    var formats: [SavedCommandFormat] {
        switch self {
        case .feedback: [.original, .followUp]
        case .reading: [.reading]
        case .question: [.rewrite]
        case .selection, .note, .dictation:
            [.original, .quote, .checklist, .openTasks, .rewrite, .review, .recap, .bugReport, .weekly, .meeting]
        }
    }

    var producesText: Bool { self != .reading && self != .feedback }
}

enum SavedCommandFormat: String, CaseIterable, Codable, Sendable {
    case original, quote, openTasks, checklist, rewrite, review, followUp, recap, bugReport, weekly, meeting, reading

    var label: String {
        switch self {
        case .original: "Keep as is"
        case .quote: "Quote"
        case .openTasks: "Open tasks"
        case .checklist: "Checklist"
        case .rewrite: "Rewrite"
        case .review: "Review questions"
        case .followUp: "Check my feedback"
        case .recap: "Short recap"
        case .bugReport: "Bug report"
        case .weekly: "Weekly update"
        case .meeting: "Decisions and action items"
        case .reading: "Reading setup"
        }
    }

    var requiresModel: Bool { prompt != nil }

    var instructionSummary: String? {
        switch self {
        case .review: "Asks about risks, how you’d notice a problem and how you’d undo it."
        case .followUp: "Compares both versions with your comment. You decide whether to resolve or approve."
        case .recap: "Asks for the main points, with facts and suggestions kept apart."
        case .bugReport: "Asks for a title, steps, expected and actual behavior. Missing details should be marked unknown."
        case .weekly: "Asks for what shipped, what’s blocked and what’s next."
        case .meeting: "Asks for decisions and tasks. Owners and dates should appear only if you mention them."
        case .original, .quote, .openTasks, .checklist, .rewrite, .reading: nil
        }
    }

    var prompt: String? {
        switch self {
        case .rewrite:
            QuickOpenFormat.rewrite.instruction
        case .review:
            "Ask concise questions about risks, failure detection and rollback in this plan."
        case .followUp:
            "Compare the revised passage with the original and the shared feedback. Cite what changed and what remains unclear. Leave approval and resolution to the reviewer."
        case .recap:
            "Summarize the main points briefly. Keep facts and suggestions distinct."
        case .bugReport:
            "Draft a bug report with a title, steps, expected and actual behavior. Mark missing details as unknown."
        case .weekly:
            "Draft a short update with sections for what shipped, blockers and next steps. Use only the supplied facts."
        case .meeting:
            "Separate decisions and action items. Use Markdown checkboxes for agreed tasks. Include owners and deadlines only when mentioned. Keep proposals separate."
        case .original, .quote, .openTasks, .checklist, .reading: nil
        }
    }
}

enum SavedCommandDestination: Codable, Hashable, Sendable {
    case current
    case chosen(DocumentID, root: LibraryRootIdentity, fileNumber: UInt64)
    case newNote
    case privateDraft
    case clipboard
    case ask

    var label: String {
        switch self {
        case .current: "End of current note"
        case .chosen(let id, _, _): "End of \(id.relativePath)"
        case .newNote: "New note"
        case .privateDraft: "Unsaved note"
        case .clipboard: "Clipboard"
        case .ask: "Ask each time"
        }
    }
}

/// A closed set keeps app shortcuts and VoiceOver's Control-Option chords
/// unavailable even to a hand-edited command file.
enum SavedCommandShortcut: String, CaseIterable, Codable, Sendable {
    case one = "1", two = "2", three = "3", four = "4", five = "5"
    case six = "6", seven = "7", eight = "8", nine = "9"

    var label: String { "⌃⌘" + rawValue }
    var key: KeyEquivalent { KeyEquivalent(Character(rawValue)) }
    var modifiers: EventModifiers { [.control, .command] }

    init?(event: NSEvent) {
        guard event.type == .keyDown, !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift, .function]) == [.command, .control],
              let character = event.charactersIgnoringModifiers else { return nil }
        if let digit = Self(rawValue: character) {
            self = digit
            return
        }
        // Some layouts need Shift for digits. Match the physical top row, as the editor does.
        guard character != "0", let index = [18, 19, 20, 21, 23, 22, 26, 28, 25].firstIndex(of: event.keyCode) else { return nil }
        self = Self.allCases[index]
    }
}

struct SavedReadingSetup: Codable, Hashable, Sendable {
    var typeface: ReadingTypeface = .newYorkSerif
    var fontSize: Double = 20
    var themeID = "parchment"
    var sidebarVisible = false

    func resolvedTheme(customThemes: [ThemeDefinition]) -> ThemeDefinition {
        ThemeCatalog.builtInTheme(id: themeID) ?? customThemes.first { $0.id == themeID }
            ?? AppearancePreferences(selectedLightThemeID: "parchment").resolvedTheme(for: .light)
    }
}

/// A recipe only. Source text, model replies and service configuration belong to a run.
struct SavedCommand: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    var input: SavedCommandInput = .selection
    var format: SavedCommandFormat = .original
    var instructions = ""
    var includeSource = false
    var includeDate = false
    var tag = ""
    var destination: SavedCommandDestination = .ask
    var reading = SavedReadingSetup()
    var shortcut: SavedCommandShortcut?
    var choosePhoto: Bool?

    var symbol: String {
        if input == .question { return "text.bubble" }
        return switch format {
        case .original: input == .feedback ? "arrow.triangle.2.circlepath" : "text.alignleft"
        case .quote: "text.quote"
        case .openTasks: "calendar"
        case .checklist: "checklist"
        case .rewrite: "pencil.line"
        case .review: "questionmark.bubble"
        case .followUp: "bubble.left.and.bubble.right"
        case .recap: "text.justify.left"
        case .bugReport: "ladybug"
        case .weekly: "paperplane"
        case .meeting: "waveform"
        case .reading: "book"
        }
    }

    /// The complete instruction for the Utility model. A rewrite sends the saved
    /// words exactly. Its default applies only when nobody wrote their own.
    var modelInstruction: String? {
        guard let prompt = format.prompt else { return nil }
        if format == .rewrite {
            return instructions.contains { !$0.isWhitespace } ? instructions : prompt
        }
        return instructions.isEmpty ? prompt : prompt + "\n" + instructions
    }

    static var examples: [Self] {
        [
            Self(name: "Clip to research", format: .quote, includeSource: true),
            Self(name: "Pick up tomorrow", input: .note, format: .openTasks, includeSource: true),
            Self(name: "Challenge this plan", format: .review, includeSource: true, destination: .privateDraft),
            Self(name: "Check my feedback", input: .feedback, format: .followUp, destination: .privateDraft),
            Self(name: "Draft a bug report", input: .dictation, format: .bugReport, destination: .clipboard),
            Self(name: "Draft Friday’s update", format: .weekly, destination: .clipboard),
            Self(name: "Wrap up a meeting", input: .dictation, format: .meeting, destination: .current),
            Self(name: "Settle in to read", input: .reading, format: .reading, destination: .privateDraft)
        ]
    }
}
