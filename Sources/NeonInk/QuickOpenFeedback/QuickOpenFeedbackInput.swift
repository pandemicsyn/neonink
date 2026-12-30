import Darwin
import Foundation
import NeonInkCore

struct QuickOpenFeedbackInput: Sendable {
    let documentID: DocumentID
    let threadID: UUID
    let revision: String
    let comment: String
    let earlier: String
    let current: String
    private let generation: UInt64
    private let selection: NSRange?
    private let grant: UUID
    private let comments: CommentVersion

    var text: String {
        "Shared comment\n\(comment)\n\nEarlier passage\n\(earlier)\n\nCurrent passage\n\(current)"
    }

    /// The shared store publishes all thread changes by atomic replacement.
    /// Bind the actor read on both sides so even a reply or resolution in another
    /// process invalidates this preview without synchronously decoding the store.
    private struct CommentVersion: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanos: Int

        init?(_ store: SharedCommentStore) {
            var info = stat()
            guard lstat(store.storageFileURL.path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    @MainActor
    private static func sharing(in store: AppStore, for id: DocumentID, revision: String) -> UUID? {
        let key = id.libraryID
        guard store.currentDocumentID == id, store.currentDocumentRevision == revision,
              !store.isLoadingDocument, let loaded = store.loadedDocument, loaded.id == id,
              loaded.contentRevision == revision, loaded.canRenderRichMarkdown, !loaded.isTruncatedExcerpt,
              !store.sourceEditor.session.hasUnsavedChanges,
              !store.offlineLibraryIDs.contains(key), store.mcpAccessStoreError == nil,
              store.mcpGrantStatus(for: key).effectiveLevel != .off,
              let library = store.library(for: key), library.pendingReviewReset == nil,
              let authorized = try? store.mcpAccessStore.authorizeRead(libraryID: key),
              authorized.rootIdentity == library.rootIdentity, authorized.exclusions == LibraryFileSystem.normalizedExclusions(library.exclusions),
              (try? MCPReadService.canonicalPath(library: authorized, path: id.relativePath)) == id.relativePath
        else { return nil }
        return try? store.mcpAccessStore.sharingID(for: key)
    }

    @MainActor
    func stillCurrent(in store: AppStore) -> Bool {
        store.passageSelection.documentGeneration == generation
            && store.passageSelection.selectionSummary.utf16Range == selection
            && Self.sharing(in: store, for: documentID, revision: revision) == grant
            && CommentVersion(store.sharedCommentStore) == comments
    }

    enum Unavailable: LocalizedError {
        case document, comments, earlier, unchanged, passage, content, tooLong, changed

        var errorDescription: String? {
            switch self {
            case .document: "Open a saved Markdown note in a library you share with agents. Check sharing in Settings → Agents."
            case .comments: "There are no open shared comments to compare. Add one in Review."
            case .earlier: "The version you commented on isn’t available. Open Review to check the saved versions."
            case .unchanged: "This note hasn’t changed since you commented. Try again after the next edit."
            case .passage: "We couldn’t match the commented passage in both versions. Open Review to compare them yourself."
            case .content: "The comment or its passage includes a link, file path or markup we can’t include here. Open Review to compare the versions yourself."
            case .tooLong: "The comment or its passage is too long to compare here. Open Review to compare the versions yourself."
            case .changed: "The note, comments or sharing settings changed. Check the feedback again before you continue."
            }
        }
    }

    /// Open comments left out of the choices, by reason.
    struct Omitted: Equatable, Sendable {
        var version = 0
        var passage = 0
        var content = 0
        var tooLong = 0

        var summary: String? {
            let total = version + passage + content + tooLong
            guard total > 0 else { return nil }
            if total == 1 {
                let reason = version > 0 ? "it was left on a different version"
                    : tooLong > 0 ? "it or its passage is too long"
                    : passage > 0 ? "we couldn’t match its passage" : "it or its passage includes a link, file path or markup"
                return "1 open comment isn’t shown because \(reason). You can read it in Review."
            }
            var reasons: [String] = []
            if version > 0 { reasons.append("\(version) on a different version") }
            if passage > 0 { reasons.append("\(passage) with a passage we couldn’t match") }
            if content > 0 { reasons.append("\(content) with a link, file path or markup in the comment or passage") }
            if tooLong > 0 { reasons.append("\(tooLong) with a comment or passage that’s too long") }
            let list = reasons.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
            return "\(total) open comments aren’t shown. We left out \(list). You can read them in Review."
        }
    }

    struct Choices: Sendable {
        var inputs: [QuickOpenFeedbackInput] = []
        var omitted = Omitted()
    }

    @MainActor
    static func choices(in store: AppStore) async throws -> Choices {
        guard let loaded = store.loadedDocument, let library = store.library(for: loaded.id.libraryID),
              let grant = sharing(in: store, for: loaded.id, revision: loaded.contentRevision) else { throw Unavailable.document }
        let id = loaded.id
        let revision = loaded.contentRevision
        let generation = store.passageSelection.documentGeneration
        let selection = store.passageSelection.selectionSummary.utf16Range
        let shared = store.sharedCommentStore
        guard let version = CommentVersion(shared) else { throw Unavailable.comments }
        let threads = try await shared.threads(for: id).filter {
            $0.documentID == id && !$0.isResolved && $0.resolvedAt == nil && $0.messages.first?.author == .human
        }
        guard !threads.isEmpty else { throw Unavailable.comments }
        guard let baseline = await store.revisionReviewStore?.baselineSnapshot(for: id),
              baseline.metadata.documentID == id, baseline.metadata.format == .markdown,
              threads.contains(where: { $0.anchor.anchoredRevision == baseline.metadata.authority.revision })
        else { throw Unavailable.earlier }
        let earlierRevision = baseline.metadata.authority.revision
        guard earlierRevision != revision else { throw Unavailable.unchanged }
        let theme = store.activeThemeSnapshot
        let work = Task.detached(priority: .userInitiated) {
            var choices = Choices()
            let anchored = threads.filter { $0.anchor.anchoredRevision == baseline.metadata.authority.revision }
            choices.omitted.version = threads.count - anchored.count
            // Editor previews have no revision. Verify the snapshot bytes and
            // use their saved revision when resolving the earlier anchor.
            guard DocumentRevisionHasher.sha256Hex(data: Data(baseline.text.utf8)) == earlierRevision else {
                throw Unavailable.earlier
            }
            // Read the earlier version with the same settings as the open note.
            let earlier = DocumentLoader.preview(baseline.text, path: id.relativePath, in: library)
            let comparable = earlier.dialect == loaded.dialect
            for surface in [AnchorSurfaceKind.markdownSource, .renderedMarkdown, .htmlVisibleText] {
                let group = anchored.filter { $0.anchor.surface == surface }
                guard !group.isEmpty, !Task.isCancelled else { continue }
                var before: QuickOpenFeedbackPassages?
                var after: QuickOpenFeedbackPassages?
                if comparable, surface == .markdownSource {
                    before = QuickOpenFeedbackPassages(source: earlier, revision: earlierRevision)
                    after = QuickOpenFeedbackPassages(source: loaded, revision: revision)
                } else if comparable, surface == .renderedMarkdown {
                    before = await QuickOpenFeedbackPassages(reading: earlier, revision: earlierRevision, theme: theme)
                    after = await QuickOpenFeedbackPassages(reading: loaded, revision: revision, theme: theme)
                }
                for thread in group {
                    guard let body = thread.messages.first?.body else { continue }
                    guard body.utf8.count <= 4000 else {
                        choices.omitted.tooLong += 1
                        continue
                    }
                    guard shareable(body) else {
                        choices.omitted.content += 1
                        continue
                    }
                    guard let original = before?.original(thread.anchor), let source = before,
                          let current = after?.following(thread.anchor, from: original, in: source) else {
                        choices.omitted.passage += 1
                        continue
                    }
                    guard original.text.utf8.count <= 1600, current.text.utf8.count <= 1600 else {
                        choices.omitted.tooLong += 1
                        continue
                    }
                    guard shareable(original.text), shareable(current.text) else {
                        choices.omitted.content += 1
                        continue
                    }
                    choices.inputs.append(Self(documentID: id, threadID: thread.id, revision: revision, comment: body, earlier: original.text, current: current.text,
                                               generation: generation, selection: selection, grant: grant, comments: version))
                }
            }
            return choices
        }
        let choices = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        try Task.checkCancellation()
        guard let first = choices.inputs.first else {
            if choices.omitted.passage > 0 { throw Unavailable.passage }
            if choices.omitted.tooLong > 0 { throw Unavailable.tooLong }
            throw Unavailable.content
        }
        guard first.stillCurrent(in: store) else { throw Unavailable.changed }
        return choices
    }

    /// Everyday uses of a slash. Anything else could be a path, so it stays out.
    private static let everydaySlash = #"(?i)(?<![\w./~:@\-])(?:and/or|either/or|yes/no|on/off|true/false|pass/fail|before/after|read/write|input/output|he/she|his/her|they/them|n/a|a/b|i/o|ci/cd|\d{1,3}/\d{1,3}(?:/\d{2,4})?)(?![\w/\-]|\.\w)"#

    static func shareable(_ value: String) -> Bool {
        value.utf8.count <= 4000 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.replacingOccurrences(of: everydaySlash, with: " ", options: .regularExpression)
            .range(of: #"[<>/\\]|%%|\[\[|\]\(|\uFFFC"#, options: .regularExpression) == nil
    }
}
