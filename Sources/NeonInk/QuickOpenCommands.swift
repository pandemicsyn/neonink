import Foundation
import NeonInkCore

enum QuickOpenRoute: Equatable {
    case search
    case actions(DocumentID)
    case preview(QuickOpenAdjustment)
    case ask(String)
    case agent(String)
    case askByVoice
    case compose(QuickOpenComposition)
    case savedCommands
    case savedCommand(SavedCommand)
}

enum QuickOpenAdjustment: Hashable {
    case theme(ThemeDefinition)
    case size(Double)
}

enum QuickOpenAction: Hashable {
    case open(DocumentID)
    case heading(DocumentID, OutlineHeading)
    case headings
    case newNote
    case chooseFolder
    case searchText(String)
    case settings(NeonInkSettingsTab?)
    case preview(QuickOpenAdjustment)
    case ask(String)
    case workWithAgent
    case compose(QuickOpenComposition)
    case savedCommands
    case savedCommand(UUID)
}

struct QuickOpenCommand: Identifiable {
    let id: QuickOpenAction
    let title: String
    let symbol: String
    var detail = ""
    var shortcut = ""
    var aliases = ""
    var available = true
    var spokenShortcut = ""

    func matches(_ terms: String) -> Bool {
        let text = title + " " + aliases
        return terms.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }
}

struct QuickOpenQuery: Equatable {
    enum Mode { case files, commands, headings, ask }
    let mode: Mode
    let text: String

    init(_ query: String) {
        let raw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        switch raw.first {
        case ">": mode = .commands
        case "#": mode = .headings
        case "?": mode = .ask
        default: mode = .files
        }
        text = mode == .files ? raw : raw.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var terms: String {
        text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "?"))
            .replacing(/^((where|how) (do|can) i )?(change|find|set up|edit|configure|open|show|go to|take me to|switch to|try|use|set) (my |the )?/, with: "")
            .replacing(/^(theme to |settings |preferences )/, with: "")
            .replacing(/\ (settings|preferences|theme)$/, with: "")
    }

    var question: QuickOpenCommand {
        QuickOpenCommand(id: .ask(mode == .ask ? text : ""), title: "Ask My Notes", symbol: "text.bubble",
                         detail: mode == .ask ? "Ask a read-only agent to search your notes." : "",
                         shortcut: "?", aliases: "chat question answer research")
    }

    func writingActions(selection: Bool) -> [QuickOpenCommand] {
        let actions: [QuickOpenComposition] = [.checklist, .rewrite, .memo]
        let edits = actions.map { action in
            let available = action == .memo || selection
            return QuickOpenCommand(id: .compose(action), title: action.title, symbol: action.symbol,
                                    detail: available ? "" : "Select text in a note first.", aliases: action.aliases, available: available)
        }
        if mode == .files && text.isEmpty {
            return selection ? Array(edits.prefix(2)) : [question, edits[2]]
        }
        let agent = QuickOpenCommand(id: .workWithAgent, title: "Work with an Agent", symbol: "sparkles",
                                     detail: "Use agent tools and make changes in writable libraries.", aliases: "use agent edit organize")
        var matches = ([question, agent] + edits).filter { $0.matches(terms) }
        let settingsTerms = ["utility model", "questions and rewrites", "rewrites"]
        if terms.count >= 2, settingsTerms.contains(where: { $0.hasPrefix(terms) }) {
            matches.append(.init(id: .settings(.suggestions), title: "Questions and Rewrites…", symbol: "gearshape",
                                 detail: "Choose a service and which libraries it can use."))
        }
        return matches
    }

    /// Commands people named themselves. A short list keeps files in view.
    /// Typing `>` shows every match.
    func savedCommands(_ commands: [SavedCommand], hint: (SavedCommand) -> String?) -> [QuickOpenCommand] {
        guard mode == .commands || (mode == .files && !text.isEmpty) else { return [] }
        // A name can itself start with “Open” or end in “theme”. Prefer
        // literal matches before interpreting those words as instructions.
        let words = text.split(whereSeparator: \.isWhitespace)
        let fallback = terms.split(whereSeparator: \.isWhitespace)
        var exact: [SavedCommand] = [], literal: [SavedCommand] = [], other: [SavedCommand] = []
        for command in commands {
            if command.name.localizedCaseInsensitiveCompare(text) == .orderedSame {
                exact.append(command)
            } else if words.allSatisfy({ command.name.localizedStandardContains(String($0)) }) {
                literal.append(command)
            } else if !fallback.isEmpty, fallback.allSatisfy({ command.name.localizedStandardContains(String($0)) }) {
                other.append(command)
            }
        }
        let matches = exact + literal + other
        return matches.prefix(mode == .files ? 3 : matches.count).map { command in
            let hint = hint(command)
            return QuickOpenCommand(id: .savedCommand(command.id), title: command.name, symbol: command.symbol,
                                    detail: hint ?? command.input.label + " · " + (command.format.requiresModel ? "Uses AI" : "On this Mac"),
                                    shortcut: command.shortcut?.label ?? "", available: hint == nil,
                                    spokenShortcut: command.shortcut?.spokenLabel ?? "")
        }
    }

    func manageSavedCommands(isEmpty: Bool, failed: Bool) -> QuickOpenCommand? {
        let command = QuickOpenCommand(id: .savedCommands, title: "Saved Commands…", symbol: "command",
                                       detail: failed ? "Your commands need attention. Open to see why." : isEmpty ? "Save steps you use often." : "",
                                       aliases: "my manage new create edit delete shortcut repeat")
        return command.matches(terms) ? command : nil
    }

    func headings(in id: DocumentID, outline: [OutlineHeading]) -> [QuickOpenCommand] {
        outline.filter { text.isEmpty || $0.title.localizedStandardContains(text) }.map {
            QuickOpenCommand(id: .heading(id, $0), title: $0.title, symbol: "number",
                             detail: $0.headingPath.dropLast().joined(separator: " › "))
        }
    }

    func commands(appearance: AppearancePreferences, current: ResolvedThemeSnapshot, canCreate: Bool,
                  canSearch: Bool, hasDocument: Bool, writingDetail: () -> String) -> [QuickOpenCommand] {
        let words = terms
        let themes = ThemeCatalog.builtInThemes + appearance.customThemes
        let theme = themes.first { $0.name.lowercased() == words }
        let requested = words.wholeMatch(of: /(?:(?:text|font|type)(?: size)? (?:to )?)?([0-9]{2})(?: ?pt| points?)?/)
            .flatMap { Double($0.1) }.flatMap { ReadingTypographySettings.fontSizeRange.contains($0) ? $0 : nil }
        let size = requested ?? current.typography.fontSize
        let sizeCommand = QuickOpenCommand(id: .preview(.size(size)), title: requested == nil ? "Text Size" : "Preview Text at \(Int(size)) pt",
                                           symbol: "textformat.size", shortcut: "\(Int(current.typography.fontSize)) pt",
                                           aliases: "font size type larger smaller bigger")
        let themeCommand = QuickOpenCommand(id: .preview(.theme(theme ?? current.theme)), title: theme.map { "Try \($0.name)" } ?? "Change Theme",
                                            symbol: "paintpalette", shortcut: current.theme.name, aliases: "colors colours dark light mode themes")
        if requested != nil { return [sizeCommand] }
        if theme != nil { return [themeCommand] }

        var options: [QuickOpenCommand] = []
        if canCreate { options.append(.init(id: .newNote, title: "New Note", symbol: "square.and.pencil", shortcut: "⌘N", aliases: "create")) }
        if hasDocument { options.append(.init(id: .headings, title: "Jump to a Heading", symbol: "number", shortcut: "#", aliases: "outline headings sections")) }
        if canSearch { options.append(.init(id: .searchText(""), title: "Search Text", symbol: "magnifyingglass", shortcut: "⌥⌘F", aliases: "full text find words")) }
        let settings = QuickOpenCommand(id: .settings(nil), title: "Open Settings…", symbol: "gearshape", shortcut: "⌘,", aliases: "preferences options")
        if mode == .files && text.isEmpty {
            return Array(options.prefix(2)) + [settings]
        }
        options += [settings, themeCommand, sizeCommand, .init(id: .chooseFolder, title: "Add Library…", symbol: "folder.badge.plus", shortcut: "⇧⌘O", aliases: "choose folder")]
        var hits = options.filter { $0.matches(words) }
        let allSettings = ["settings", "preferences"].contains(words)
        let writing = words.contains("autocomplete") || words.contains("suggestion") || words.contains("dictat") || words.contains("voice")
        for tab in NeonInkSettingsTab.allCases where allSettings || tab.matches(words) || (tab == .suggestions && writing) {
            let detail = tab == .suggestions && writing ? writingDetail() : ""
            hits.append(.init(id: .settings(tab), title: tab.title, symbol: tab.systemImage, detail: detail))
        }
        return hits
    }
}

@MainActor extension AppStore {
    func quickOpenWritingDetail(for query: String) -> String {
        if query.localizedCaseInsensitiveContains("dictat") { return "Dictation runs on this Mac. Choose a shortcut or speech model." }
        let service = suggestionService
        if query.localizedCaseInsensitiveContains("voice") {
            if service.voiceChoice == nil { return "Choose a writing service to set up Write by Voice." }
            return service.voiceEnabled ? "Write by Voice is on." : "Write by Voice is off. Turn it on or check its service in Writing settings."
        }
        if service.autocomplete == nil { return "Choose a writing service to set up Autocomplete." }
        if service.autocompletePaused { return "Autocomplete is paused." }
        if !service.isReady { return "Check your Autocomplete service and model." }
        if let id = currentDocumentID?.libraryID, !service.isOn(for: id) { return "Autocomplete is off for this library." }
        return "Choose which libraries can use Autocomplete."
    }
}
