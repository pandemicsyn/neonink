import Foundation
import NeonInkCore
import NeonInkKit

enum QuickOpenComposition: Hashable {
    case checklist, rewrite, memo

    var title: String {
        switch self {
        case .checklist: "Turn selection into a checklist"
        case .rewrite: "Rewrite selection"
        case .memo: "Dictate a note"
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
        case .checklist: "tasks to do selected words list"
        case .rewrite: "edit shorter shorten rephrase selected text model"
        case .memo: "voice memo dictate meeting record transcript speech"
        }
    }
}

enum QuickOpenChecklist {
    static func render(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let indent = line.prefix(while: \.isWhitespace)
            let item = line.dropFirst(indent.count).trimmingCharacters(in: .whitespaces)
                .replacing(/^(?:[-*+•]|[0-9]{1,9}[.)])\s+/, with: "")
                .replacing(/^☑\s*/, with: "[x] ")
                .replacing(/^☐\s*/, with: "[ ] ")
            guard !item.isEmpty else { return nil }
            let prefix = item.firstMatch(of: /^\[[ xX]\](?:\s|$)/) == nil ? "- [ ] " : "- "
            return String(indent) + prefix + item
        }
        guard !lines.isEmpty else { return "" }
        return preservingBreaks(of: text, around: lines.joined(separator: "\n"))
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
        }.joined(separator: "\n")
    }

    /// A selection made by triple-clicking often owns a paragraph separator.
    /// Retain both boundaries so an edit cannot merge the adjoining paragraphs.
    static func preservingBreaks(of source: String, around result: String) -> String {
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
    case replace, current, newNote, privateDraft, clipboard

    var label: String {
        switch self {
        case .replace: "Replace selection"
        case .current: "End of this note"
        case .newNote: "New note"
        case .privateDraft: "Private draft"
        case .clipboard: "Clipboard"
        }
    }
}

enum QuickOpenFormat: String, Hashable, CaseIterable {
    case original, checklist, meeting, rewrite

    var title: String {
        switch self {
        case .original: "Keep the words"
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

        var text: String {
            switch self {
            case let .text(input): input.text
            case let .dictation(transcript): transcript
            }
        }

        var id: DocumentID? {
            switch self {
            case let .text(input): input.documentID
            case .dictation: nil
            }
        }

        var checklistText: String {
            if case let .text(input) = self { return input.checklistText }
            return text
        }

        var canReplace: Bool {
            if case let .text(input) = self { return input.canReplaceSelection }
            return false
        }

        func matches(_ store: AppStore) -> Bool {
            switch self {
            case let .text(input): input.stillCurrent(in: store)
            case .dictation: true
            }
        }
    }

    let input: Input
    let source: CommandDestination?
    let currentID: DocumentID?
    let current: CommandDestination?

    var outputs: [QuickOpenOutput] {
        var choices: [QuickOpenOutput] = []
        if input.canReplace, source?.selection != nil, source?.writable == true { choices.append(.replace) }
        if current?.writable == true { choices.append(.current) }
        return choices + [.newNote, .privateDraft, .clipboard]
    }

    func outputs(for format: QuickOpenFormat) -> [QuickOpenOutput] {
        guard format == .checklist || format == .meeting, let selection = source?.selection,
              !QuickOpenChecklist.coversWholeLines(selection) else { return outputs }
        return outputs.filter { $0 != .replace }
    }

    func defaultDestination(for format: QuickOpenFormat, in store: AppStore) -> QuickOpenOutput {
        let options = outputs(for: format)
        if options.contains(.replace) { return .replace }
        if input.id == nil { return store.creationLibraries.isEmpty ? .privateDraft : .newNote }
        return .clipboard
    }

    static func capture(_ input: Input, in store: AppStore) async throws -> Self {
        let id = store.currentDocumentID
        let selection = CommandSelection(store)
        var source: CommandDestination?
        if let documentID = input.id {
            let revision = selection?.revision ?? store.currentDocumentRevision
            let loaded = try await CommandDestination.preview(documentID, in: store, origin: selection)
            guard loaded.revision == revision, input.matches(store) else { throw CommandDestination.Failure.changed }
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
        try Task.checkCancellation()
        return Self(input: input, source: source, currentID: id, current: current)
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
