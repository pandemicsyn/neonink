import Foundation
import NeonInkCore
import NeonInkKit

enum QuickOpenComposition: Hashable {
    case checklist, rewrite, memo

    var title: String {
        switch self {
        case .checklist: "Make a Checklist"
        case .rewrite: "Rewrite Selection"
        case .memo: "Dictate a Note"
        }
    }

    var symbol: String {
        switch self {
        case .checklist: "checklist"
        case .rewrite: "pencil.line"
        case .memo: "waveform"
        }
    }

    var aliases: String {
        switch self {
        case .checklist: "turn selection into tasks to do selected words list"
        case .rewrite: "edit shorter shorten rephrase selected text model"
        case .memo: "voice memo dictate dictation meeting record transcript speech"
        }
    }
}

enum QuickOpenChecklist {
    private static func separator(in text: String) -> String {
        text.contains(Character("\r\n")) && !text.contains(Character("\n")) ? "\r\n" : "\n"
    }

    static func render(_ text: String, mergeContinuations: Bool = true) -> String {
        let source = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let continuations = mergeContinuations && source.count > 1 ? SavedCommand.selectedContinuations(source.joined(separator: "\n")) : []
        var lines: [String] = []
        for (index, line) in source.enumerated() {
            let words = line.drop(while: \.isWhitespace)
            // Even a marker that Markdown treats as lazy continuation
            // (such as a list starting at 2) starts a separate task here.
            if continuations.contains(index), !lines.isEmpty,
               words.firstMatch(of: /^(?:[-*+•]|[0-9]{1,9}[.)]|\[[ xX]\]|☑|☐)(?:\s|$)/) == nil {
                lines[lines.count - 1] += " " + words.trimmingCharacters(in: .whitespaces)
                continue
            }
            let indent = line[..<words.startIndex]
            let item = words.trimmingCharacters(in: .whitespaces)
                .replacing(/^(?:[-*+•]|[0-9]{1,9}[.)])\s+/, with: "")
                .replacing(/^☑\s*/, with: "[x] ")
                .replacing(/^☐\s*/, with: "[ ] ")
            guard !item.isEmpty else { continue }
            let prefix = item.firstMatch(of: /^\[[ xX]\](?:\s|$)/) == nil ? "- [ ] " : "- "
            lines.append(String(indent) + prefix + item)
        }
        guard !lines.isEmpty else { return "" }
        return preservingBreaks(of: text, around: lines.joined(separator: separator(in: text)))
    }

    /// A list copied out of its parent has no enclosing item. Its first
    /// task must start at the margin or Markdown may parse it as code.
    static func standalone(_ checklist: String) -> String {
        var margin = Int.max
        return checklist.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            let spaces = line.prefix(while: \.isWhitespace)
            guard spaces.endIndex != line.endIndex else { return "" }
            let width = spaces.reduce(0) { $0 + ($1 == "\t" ? 4 - $0 % 4 : 1) }
            margin = min(margin, width)
            return String(repeating: " ", count: width - margin) + line[spaces.endIndex...]
        }.joined(separator: separator(in: checklist))
    }

    /// A selection made by triple-clicking often owns a paragraph separator.
    /// Retain both boundaries so an edit cannot merge the adjoining paragraphs.
    static func preservingBreaks(of source: String, around result: String, quote: Bool = false) -> String {
        if quote {
            // Each quote line already owns its indentation, after the marker.
            let first = source.prefix(while: \.isNewline)
            let last = source.reversed().prefix(while: \.isNewline).reversed()
            return String(first) + result.trimmingCharacters(in: .newlines) + String(last)
        }
        let first = source.prefix(while: \.isWhitespace)
        guard first.endIndex != source.endIndex else { return "" }
        let last = source.reversed().prefix(while: \.isWhitespace).reversed()
        return String(first) + result.trimmingCharacters(in: .whitespacesAndNewlines) + String(last)
    }

    static func coversWholeLines(_ selection: CommandSelection) -> Bool {
        guard let bounds = Range(selection.range, in: selection.text), !bounds.isEmpty else { return false }
        let before = selection.text[..<bounds.lowerBound].last
        let after = selection.text[bounds.upperBound...].first
        return (before == nil || before?.isNewline == true) &&
            (after == nil || after?.isNewline == true || selection.text[bounds].last?.isNewline == true)
    }
}

enum QuickOpenOutput: Hashable {
    case replace, current, chosen, newNote, privateDraft, clipboard
    /// The command asks each time. Nothing can be written until someone chooses.
    case undecided

    var label: String {
        switch self {
        case .replace: "Replace selection"
        case .current: "End of this note"
        case .chosen: "End of the chosen note"
        case .newNote: "New note"
        case .privateDraft: "Unsaved note"
        case .clipboard: "Clipboard"
        case .undecided: "Choose a destination…"
        }
    }
}

enum QuickOpenFormat: String, Hashable, CaseIterable {
    case original, checklist, meeting, rewrite

    var title: String {
        switch self {
        case .original: "Keep as is"
        case .checklist: "Checklist"
        case .meeting: "Decisions and action items"
        case .rewrite: "Rewrite"
        }
    }

    var needsModel: Bool { self == .meeting || self == .rewrite }

    var instruction: String {
        switch self {
        case .meeting: "Separate decisions and action items. Use Markdown checkboxes for agreed tasks. Include owners and deadlines only when mentioned. Keep proposals separate."
        case .rewrite: "Make this shorter and clearer. Keep the meaning and tone."
        case .original, .checklist: ""
        }
    }
}

/// One invocation, never persisted. The in-memory capture protects unsaved
/// work. The pinned disk read also catches changes ahead of the file watcher.
@MainActor struct QuickOpenMaterial {
    @MainActor enum Input {
        case text(QuickOpenTextInput)
        case dictation(String)
        case feedback(QuickOpenFeedbackInput)

        var text: String {
            switch self {
            case let .text(input): input.text
            case let .dictation(transcript): transcript
            case let .feedback(input): input.text
            }
        }

        var id: DocumentID? {
            switch self {
            case let .text(input): input.documentID
            case .dictation: nil
            case let .feedback(input): input.documentID
            }
        }

        var sourceLink: String? {
            if case let .text(input) = self { return input.sourceLink }
            return nil
        }

        var checklistText: String {
            if case let .text(input) = self { return input.checklistText }
            return text
        }

        var canReplace: Bool {
            if case let .text(input) = self { return input.canReplaceSelection }
            return false
        }

        func requiresSource(for destination: QuickOpenOutput) -> Bool {
            switch self {
            case .feedback: true
            // For speech only the current note itself can go stale.
            case .dictation: destination == .current
            case .text: destination != .clipboard && destination != .privateDraft
            }
        }

        func matches(_ store: AppStore) -> Bool {
            switch self {
            case let .text(input): input.stillCurrent(in: store)
            case .dictation: true
            case let .feedback(input): input.stillCurrent(in: store)
            }
        }
    }

    let input: Input
    let source: CommandDestination?
    let currentID: DocumentID?
    let current: CommandDestination?
    var chosen: QuickOpenChosenNote?

    var outputs: [QuickOpenOutput] {
        if case .feedback = input { return [.privateDraft] }
        var choices: [QuickOpenOutput] = []
        if input.canReplace, source?.selection != nil, source?.writable == true { choices.append(.replace) }
        if let chosen, chosen.writable { choices.append(.chosen) }
        if current?.writable == true, chosen?.id != current?.id { choices.append(.current) }
        return choices + [.newNote, .privateDraft, .clipboard]
    }

    func outputs(for format: QuickOpenFormat, command: SavedCommand? = nil) -> [QuickOpenOutput] {
        guard command?.needsWholeLines ?? (format == .checklist || format == .meeting), let selection = source?.selection,
              !QuickOpenChecklist.coversWholeLines(selection) else { return outputs }
        return outputs.filter { $0 != .replace }
    }

    func defaultDestination(for format: QuickOpenFormat, command: SavedCommand? = nil, in store: AppStore) -> QuickOpenOutput {
        if case .feedback = input { return .privateDraft }
        if let command {
            return switch command.destination {
            case .current: .current
            case .chosen: .chosen
            case .newNote: .newNote
            case .privateDraft: .privateDraft
            case .clipboard: .clipboard
            case .ask: .undecided
            }
        }
        let options = outputs(for: format)
        if options.contains(.replace) { return .replace }
        if input.id == nil { return store.creationLibraries.isEmpty ? .privateDraft : .newNote }
        return .clipboard
    }

    /// The one place that adds a command's extras, so the preview and the
    /// confirmed change always match.
    func markdown(_ output: String, format: QuickOpenFormat, command: SavedCommand? = nil,
                  to destination: QuickOpenOutput, date: Date = .now) -> String {
        let isChecklist = command.map { $0.format == .checklist } ?? (format == .checklist)
        var result = isChecklist && destination != .replace ? QuickOpenChecklist.standalone(output) : output
        if let command { result = command.decorated(result, sourceLink: input.sourceLink, date: date, appending: destination == .current || destination == .chosen) }
        return destination == .replace ? QuickOpenChecklist.preservingBreaks(of: input.text, around: result, quote: command?.format == .quote) : result
    }

    /// Resolve a recipe against this invocation only. Never substitute the
    /// open note for missing speech, feedback or a missing selection.
    static func capture(for command: SavedCommand, transcript: String? = nil, feedback: QuickOpenFeedbackInput? = nil,
                        in store: AppStore) async throws -> Self {
        let input: Input
        switch command.input {
        case .selection: input = .text(try QuickOpenTextInput.capture(.selection, in: store))
        case .note: input = .text(try QuickOpenTextInput.capture(.note, in: store))
        case .feedback:
            guard let feedback else { throw QuickOpenFeedbackInput.Unavailable.changed }
            input = .feedback(feedback)
        case .dictation:
            guard let transcript, transcript.contains(where: { !$0.isWhitespace }) else { throw SavedCommand.RunFailure.empty }
            input = .dictation(transcript)
        case .reading, .question: throw CommandDestination.Failure.unavailable
        }
        return try await capture(input, for: command, in: store)
    }

    static func capture(_ input: Input, for command: SavedCommand? = nil, in store: AppStore) async throws -> Self {
        let id = store.currentDocumentID
        let selection = CommandSelection(store)
        var source: CommandDestination?
        if let documentID = input.id {
            let revision = selection?.revision ?? store.currentDocumentRevision
            let loaded = try await CommandDestination.preview(documentID, in: store, origin: selection)
            guard loaded.revision == revision, input.matches(store) else { throw CommandDestination.Failure.changed }
            if case let .feedback(feedback) = input, loaded.revision != feedback.revision { throw CommandDestination.Failure.changed }
            source = loaded
        }
        // A voice memo still works with no open note or when the reader is
        // showing an attachment. Don't put the current note in its request.
        var current = source
        if current == nil, let id, id.format == .markdown, store.noteDrafts.active == nil,
           !store.isPresentingWhatsNew, !store.researchCoversReader {
            let revision = selection?.revision ?? store.currentDocumentRevision
            if let note = try? await CommandDestination.preview(id, in: store, origin: selection),
               note.revision == revision, id == store.currentDocumentID { current = note }
        }
        var chosen: QuickOpenChosenNote?
        if let command { chosen = try await QuickOpenChosenNote.pin(command.destination, in: store) }
        try Task.checkCancellation()
        guard input.matches(store) else { throw CommandDestination.Failure.changed }
        return Self(input: input, source: source, currentID: id, current: current, chosen: chosen)
    }

    /// Nil when the words came from dictation or the destination is the source.
    func sourcePin(leavingFor destination: DocumentID, in store: AppStore) async throws -> QuickOpenSourcePin? {
        guard let source, source.id != destination else { return nil }
        let saved = try await CommandDestination.preview(source.id, in: store, origin: source.selection)
        guard source.selection != nil || (saved.identity == source.identity && saved.revision == source.revision) else {
            throw CommandDestination.Failure.changed
        }
        return QuickOpenSourcePin(id: saved.id, library: saved.library, revision: saved.revision, identity: saved.identity)
    }

    func append(_ markdown: String, toChosen command: SavedCommand, in store: AppStore) async throws {
        guard let chosen, let note = chosen.note, chosen.matches(command, in: store) else { throw CommandDestination.Failure.changed }
        let origin = try await sourcePin(leavingFor: note.id, in: store)
        guard input.matches(store) else { throw CommandDestination.Failure.changed }
        try await note.append(markdown, in: store) {
            chosen.matches(command, in: store) && origin?.matches(store) != false
        }
    }

    func validateSource(in store: AppStore) async throws {
        try await source?.recheck(in: store)
        try Task.checkCancellation()
        guard input.matches(store) else { throw CommandDestination.Failure.changed }
    }

    func transform(in store: AppStore, using config: UtilityConfiguration, libraryID: UUID,
                   instruction: String, stillCurrent: @escaping @MainActor () -> Bool) async throws -> String {
        try await validateSource(in: store)
        let ids = Set([input.id].compactMap { $0 })
        guard stillCurrent(), source.map({ $0.id.libraryID == libraryID }) != false else {
            throw CommandDestination.Failure.changed
        }
        let answer = try await store.runUtility(.transform(instruction: instruction, text: input.text),
                                                configuration: config, documents: ids, libraries: ids.isEmpty ? [libraryID] : []) {
            stillCurrent() && input.matches(store) && source?.matchesDisk(in: store) != false
        }
        try await validateSource(in: store)
        guard stillCurrent(), store.utilityConfiguration == config,
              input.id.map({ store.allowsUtility(for: $0) }) ?? store.suggestionService.allowsUtility(in: libraryID)
        else { throw CommandDestination.Failure.changed }
        return answer
    }
}
