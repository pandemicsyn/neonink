import Foundation
import NeonInkCore
import NeonInkKit
import Observation

/// Install on AppStore before presenting Collect. The status lookup is local only.
/// The service must check permission and budget again on send.
/// Exa text is preview-only. Only native text may be saved.
struct CollectDependencies {
    enum Availability { case off, available, budgetReached, unavailable }

    var native: any ArticleExtracting = NativeArticleExtractor()
    var research: (any WorkspaceResearch)?
    var availability: @MainActor (UUID) -> Availability = { _ in .off }
}

@MainActor @Observable
final class CollectDraft: Identifiable {
    enum Provider { case native, exa }
    enum Kind: String { case article = "Article", excerpt = "Excerpt", bookmark = "Bookmark" }

    let id = UUID()
    private let dependencies: CollectDependencies
    private(set) var location: NoteLocation?
    private(set) var parent: FilesystemIdentity?
    private(set) var probe: Task<Void, Never>?
    private(set) var request: Task<Void, Never>?
    private(set) var source: ResearchSource?
    private(set) var provider: Provider = .native
    private(set) var notice: String?
    private(set) var folderError: String?
    private var override: Provider?
    var authorization: LibraryCreationPermit?
    var saving: Bool { authorization != nil }
    var error: String?
    private var editedTitle = false
    var title = "" {
        didSet {
            editedTitle = true
            error = nil
        }
    }

    var tags = ""
    var excerpt = ""
    var kind = Kind.article {
        didSet { if kind == .bookmark { excerpt = "" } }
    }

    var link: String {
        didSet {
            guard !link.utf8.elementsEqual(oldValue.utf8) else { return }
            editedTitle = false
            resetPreview()
            updateProvider()
        }
    }

    init(dependencies: CollectDependencies, location: NoteLocation?, url: URL?) {
        self.dependencies = dependencies
        link = url?.absoluteString ?? ""
        choose(location)
    }

    var url: URL? {
        let value = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: value, encodingInvalidCharacters: false),
              NativeArticleExtractor.isEligiblePublicURL(url) else { return nil }
        return url
    }

    var hasResearch: Bool { dependencies.research != nil }

    var nativeOnly: Bool { url?.query != nil || url?.fragment != nil }

    var availability: CollectDependencies.Availability {
        guard let location, dependencies.research != nil else { return .off }
        return nativeOnly ? .unavailable : dependencies.availability(location.library.id)
    }

    private func updateProvider() {
        provider = availability == .available && override != .native ? .exa : .native
    }

    func choose(_ destination: NoteLocation?) {
        guard !saving else { return }
        if destination?.library.id != location?.library.id || destination?.library.rootIdentity != location?.library.rootIdentity {
            resetPreview()
            override = nil
        }
        location = destination
        if source == nil && request == nil && notice == nil { updateProvider() }
        error = nil
        folderError = nil
        parent = nil
        probe?.cancel()
        probe = nil
        guard let destination else { return }
        probe = Task {
            let identity = await Task.detached {
                try? LibraryCreation.existingNames(in: destination.directory, library: destination.library, probeOnly: true).identity
            }.value
            guard !Task.isCancelled else { return }
            parent = identity
            probe = nil
            if identity == nil { folderError = "Can’t save here. Choose another folder." }
        }
    }

    func validate(_ libraries: [LibraryRecord]) {
        guard let location, !libraries.contains(where: location.matches) else { return }
        authorization?.revoke()
        if !saving { choose(nil) }
        parent = nil
        folderError = "This library changed. Choose a folder again."
    }

    func invalidateFolder(_ message: String) {
        parent = nil
        folderError = message
    }

    func cancel() {
        probe?.cancel()
        request?.cancel()
        authorization?.revoke()
    }

    private func resetPreview() {
        request?.cancel()
        request = nil
        source = nil
        if !editedTitle {
            title = ""
            editedTitle = false
        }
        excerpt = ""
        notice = nil
        error = nil
    }

    func selectProvider(_ value: Provider) {
        guard value != provider, value != .exa || availability == .available else { return }
        resetPreview()
        provider = value
        override = value
    }

    var offersPreview: Bool {
        guard let source else { return true }
        // A markup-only response still used credits. Don't offer to fetch it again.
        return provider == .exa ? source.excerpts.isEmpty : previewText.isEmpty
    }

    var canPreview: Bool { offersPreview && url != nil && parent != nil && !saving && request == nil }

    func preview() {
        guard canPreview, let url, let libraryID = location?.library.id else { return }
        if provider == .exa, availability != .available {
            provider = .native
            notice = "Exa is unavailable. Preview on your Mac or save a bookmark."
            return
        }
        let chosen = provider
        resetPreview()
        request = Task {
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { request = nil } }
            do {
                let result: ResearchSource
                switch chosen {
                case .native:
                    result = try await dependencies.native.extract(url: url)
                case .exa:
                    guard let service = dependencies.research else { return }
                    result = try await service.preview(url: url, libraryID: libraryID)
                }
                guard !Task.isCancelled else { return }
                guard NativeArticleExtractor.isEligiblePublicURL(result.url) else { throw URLError(.badURL) }
                show(result)
                if chosen == .native && article == nil {
                    notice = "The full article isn’t available."
                }
            } catch {
                guard !Task.isCancelled else { return }
                if chosen == .exa {
                    provider = .native
                    notice = "Exa couldn’t get this page. Preview on your Mac or save a bookmark."
                } else {
                    bookmark()
                    notice = "We couldn’t read this page. You can still save the link."
                }
            }
        }
    }

    /// Reuse a preview from Research only within the library that requested it.
    func reusePreview(_ result: ResearchSource, libraryID: UUID) {
        guard availability == .available || availability == .budgetReached, override != .native, location?.library.id == libraryID,
              url == result.url, !result.excerpts.isEmpty, request == nil, source == nil else { return }
        provider = .exa
        show(result)
    }

    func bookmark() {
        guard let url, !saving else { return }
        resetPreview()
        show(ResearchSource(url: url, title: url.host() ?? "Bookmark"))
    }

    private func show(_ result: ResearchSource) {
        source = result
        if !editedTitle {
            // Exa titles are display-only, including for bookmarks.
            let suggested = provider == .exa ? result.url.host() ?? "Bookmark" : result.title
            title = suggested.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            if title.isEmpty { title = result.url.host() ?? "Bookmark" }
            editedTitle = false
        }
        kind = provider == .exa || previewText.isEmpty ? .bookmark : article != nil ? .article : .excerpt
    }

    var article: String? {
        guard provider == .native, let text = source?.markdown, text.contains(where: { !$0.isWhitespace }) else { return nil }
        return text
    }

    var previewText: String {
        if provider == .exa {
            return ResearchExcerpt.visibleText(source?.excerpts ?? []).joined(separator: "\n\n")
        }
        if let text = source?.excerpts.first, !text.isEmpty { return text }
        return article ?? source?.excerpts.joined(separator: "\n\n") ?? ""
    }

    var filename: String { NoteBuffer.filename(NoteBuffer.suggestion(title)) }
    var canSave: Bool {
        source != nil && (provider == .native || kind == .bookmark) && parent != nil && !saving && title.contains(where: { !$0.isWhitespace }) &&
            (kind != .excerpt || excerpt.contains(where: { !$0.isWhitespace })) && (kind != .article || article != nil)
    }

    var markdown: String? {
        guard canSave, let source else { return nil }
        let body: String? = switch kind {
        case .article: article
        case .bookmark: nil
        case .excerpt: CollectedMarkdown.quotedExcerpt(excerpt)
        }
        let labels = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let saved = provider == .exa ? ResearchSource(url: source.url, title: title) : source
        return CollectedMarkdown.render(source: saved, title: title.trimmingCharacters(in: .whitespacesAndNewlines), tags: labels, body: body)
    }
}
