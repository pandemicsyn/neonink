import Foundation
import NeonInkCore

enum QuickOpenRoute: Equatable {
    case search
    case actions(DocumentID)
    case preview(QuickOpenAdjustment)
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
}

struct QuickOpenCommand: Identifiable {
    let id: QuickOpenAction
    let title: String
    let symbol: String
    var detail = ""
    var shortcut = ""
    var aliases = ""

    func matches(_ terms: String) -> Bool {
        let text = title + " " + aliases
        return terms.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }
}

struct QuickOpenQuery: Equatable {
    enum Mode { case files, commands, headings }
    let mode: Mode
    let text: String

    init(_ query: String) {
        let raw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        switch raw.first {
        case ">": mode = .commands
        case "#": mode = .headings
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

    func headings(in id: DocumentID, outline: [OutlineHeading]) -> [QuickOpenCommand] {
        outline.filter { text.isEmpty || $0.title.localizedStandardContains(text) }.map {
            QuickOpenCommand(id: .heading(id, $0), title: $0.title, symbol: "number",
                             detail: $0.headingPath.dropLast().joined(separator: " › "))
        }
    }

    func commands(appearance: AppearancePreferences, current: ThemeDefinition, canCreate: Bool,
                  canSearch: Bool, hasDocument: Bool, writingDetail: () -> String) -> [QuickOpenCommand] {
        let words = terms
        let themes = ThemeCatalog.builtInThemes + appearance.customThemes
        let theme = themes.first { $0.name.lowercased() == words }
        let requested = words.wholeMatch(of: /(?:(?:text|font|type)(?: size)? (?:to )?)?([0-9]{2})(?: ?pt| points?)?/)
            .flatMap { Double($0.1) }.flatMap { ReadingTypographySettings.fontSizeRange.contains($0) ? $0 : nil }
        let size = requested ?? appearance.typography.fontSize
        let sizeCommand = QuickOpenCommand(id: .preview(.size(size)), title: requested == nil ? "Text Size" : "Preview Text at \(Int(size)) pt",
                                           symbol: "textformat.size", shortcut: "\(Int(appearance.typography.fontSize)) pt",
                                           aliases: "font size type larger smaller bigger")
        let themeCommand = QuickOpenCommand(id: .preview(.theme(theme ?? current)), title: theme.map { "Try \($0.name)" } ?? "Change Theme",
                                            symbol: "paintpalette", shortcut: current.name, aliases: "colors colours dark light mode themes")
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
            return service.voiceEnabled ? "Write by Voice is on." : "Write by Voice is off. Check your service and model."
        }
        if service.autocomplete == nil { return "Choose a writing service to set up Autocomplete." }
        if service.autocompletePaused { return "Autocomplete is paused." }
        if !service.isReady { return "Check your Autocomplete service and model." }
        if let id = currentDocumentID?.libraryID, !service.isOn(for: id) { return "Autocomplete is off for this library." }
        return "Choose which libraries can use Autocomplete."
    }
}
