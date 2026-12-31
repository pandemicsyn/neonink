import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkLinks

/// Keep the model's text inert. The app alone constructs the optional image
/// and citation links. One preview represents one editor append.
@MainActor
struct AskAddition {
    let answer: AskAnswer
    let configuration: UtilityConfiguration
    let destination: CommandDestination
    let photo: AskPhoto?
    let links: Bool

    /// The addition accepts prose and the numbered references issued for this
    /// turn. Never interpret model output as a path, link, markup or command.
    static func accepts(_ answer: AskAnswer) -> Bool {
        let citations = answer.citations
        let prose = answer.text.replacing(/\[[1-9][0-9]?(?:\s*,\s*[1-9][0-9]?)*\]/) { match in
            let valid = match.output.dropFirst().dropLast().split(separator: ",").allSatisfy { label in
                guard let number = Int(label.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
                return citations.contains(number)
            }
            return valid ? "" : "[]"
        }
        return !Self.prose(answer).isEmpty && !prose.contains(/[\[\]`]|<[A-Za-z!\/]|:\/\/|(?:^|\s)(?:~?\/(?=\S)|\.\.\/|www\.|\$\()|(?:^|\n)\s*(?:#!|\$ |sudo |bash |sh )/)
    }

    static func suggestedNote(in candidates: [DocumentID], question: String) -> DocumentID? {
        let words = " " + question.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ") + " "
        let matches = candidates.filter { id in
            let name = DocumentLocations.stem(id).lowercased()
            return name.count >= 3 && words.contains(" " + name + " ")
        }
        return matches.count == 1 ? matches.first : nil
    }

    static func prose(_ answer: AskAnswer) -> String {
        answer.text.replacing(/[ \t]*\[[1-9][0-9]?(?:\s*,\s*[1-9][0-9]?)*\]/, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var markdown: String? {
        guard Self.accepts(answer) else { return nil }
        let body = Self.prose(answer)
        guard !body.isEmpty else { return nil }
        var text = AskAnswer(text: body, sources: []).markdown
        if links {
            for number in answer.citations {
                let source = answer.sources[number - 1]
                guard let url = NoteLink(library: source.id.libraryID, path: source.id.relativePath, heading: nil).url else { return nil }
                let label = AskAnswer(text: source.fullName.replacing(/\s+/, with: " "), sources: []).markdown
                text += "\n\n[\(label)](\(url.absoluteString))"
            }
        }
        guard let photo else { return text }
        guard let embed = photo.markdown(to: destination.id) else { return nil }
        return text + "\n\n" + embed
    }

    static func candidates(for answer: AskAnswer, in store: AppStore) -> [DocumentID] {
        let libraries = Set(answer.sources.map { $0.id.libraryID })
        guard libraries.count == 1, let library = libraries.first, store.suggestionService.allowsUtility(in: library) else { return [] }
        guard let record = store.library(for: library), !record.isSample, record.pendingReviewReset == nil,
              record.pendingCollectionIndex == nil else { return [] }
        return (store.documentsByLibrary[library] ?? []).compactMap { item -> DocumentID? in
            guard item.id.format == .markdown, !item.isCloudOnly, !SearchExclusions.isExcluded(relativePath: item.relativePath, in: record) else { return nil }
            return item.id
        }.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
    }

    static let staleSource = "A source changed or is no longer available. Ask again to use the latest passages."

    func current(in session: AskSession) -> Bool {
        let store = session.store
        return !Task.isCancelled && (session.surface == .sheet || session.surface == .beside) &&
            store.askSession === session && session.answer == answer && session.configuration == configuration &&
            store.utilityConfiguration == configuration && store.allowsUtility(for: destination.id) &&
            destination.writable && answer.sources.allSatisfy { $0.id.libraryID == destination.id.libraryID && session.current($0) } &&
            photo?.matches(destination.library) != false
    }

    func apply(in session: AskSession) async throws {
        guard current(in: session), let markdown else { throw CommandDestination.Failure.changed }
        try await destination.append(markdown, in: session.store) {
            current(in: session)
        }
    }
}
