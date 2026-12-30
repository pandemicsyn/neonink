import AppKit
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import NeonInkRendering
import SwiftUI

@MainActor @Observable
final class MarkdownWindow: NSObject, NSWindowDelegate {
    let target: MarkdownTarget
    let session: MarkdownEditorSession
    let store: AppStore
    weak var owner: MarkdownWindows?
    let folds = MarkdownFoldState()
    var document: LoadedDocument {
        didSet {
            if oldValue.contentRevision != document.contentRevision {
                readerFind.clearMatches()
                readerFind.searchableText = { nil }
            }
            folds.refresh(document, editor: session)
        }
    }

    var hasPrivateDraft = false
    var notice: String?
    let readerFind = ReaderFindStore()
    var destination: AppStore.ScrollTarget? {
        get { readerFind.scroll.target }
        set { readerFind.scroll.target = newValue }
    }

    var revision: Int {
        get { readerFind.scroll.revision }
        set { readerFind.scroll.revision = newValue }
    }

    var busy = false
    private var window: NSWindow?

    init(target: MarkdownTarget, document: LoadedDocument, store: AppStore, owner: MarkdownWindows) {
        self.target = target
        self.document = document
        self.store = store
        self.owner = owner
        session = MarkdownEditorSession(stateURL: store.persistence.fileURL, draftStore: store.looseDrafts, scope: target.scope, file: target.id)
        super.init()
        session.onBufferChange = { [weak self] change in
            guard let self else { return }
            self.folds.refresh(self.document, editor: self.session, typing: change == .edit)
        }
        folds.refresh(document, waitForRender: document.canRenderRichMarkdown)
        if store.sourceEditor.session.savesAutomatically { session.startAutosaving() }
    }

    func show() {
        guard owner?.quitting != true else { return }
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 720), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.title = target.url.lastPathComponent
            panel.representedURL = target.url
            panel.contentView = NSHostingView(rootView: MarkdownFileView(file: self))
            panel.delegate = self
            panel.center()
            window = panel
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowDidBecomeKey(_ notification: Notification) { owner?.key = self }
    func windowDidResignKey(_ notification: Notification) {
        if owner?.key === self { owner?.key = nil }
        Task { await session.flushAutosave() }
    }

    var paneState: EditorPaneState {
        var state = session.paneState
        if busy || owner?.quitting == true {
            state.isEditable = false
            state.canSave = false
            state.canReturnToReader = false
        }
        return state
    }

    /// End field editing synchronously before AppKit starts deferred termination.
    func endEditing() -> Bool {
        guard let window else { return true }
        return window.makeFirstResponder(nil)
    }

    var needsAttention: Bool { busy || session.hasUnsavedChanges || session.needsFlushBeforeQuit }
    var canFinishAutomatically: Bool {
        !busy && session.savesAutomatically &&
            (session.hasPendingAutosave || (!session.hasUnsavedChanges && session.needsFlushBeforeQuit))
    }

    static let closePromptMessage =
        "Keep a Copy saves your edits in Neon Ink and leaves the file unchanged. Reopen the file and choose Review Changes to see them."

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !busy, endEditing() else { return false }
        guard needsAttention else { return true }
        if canFinishAutomatically {
            busy = true
            Task {
                let flushed = await session.prepareForQuit()
                busy = false
                if flushed, !session.hasUnsavedChanges { sender.close() }
                else { confirmClose(sender) }
            }
            return false
        }
        confirmClose(sender)
        return false
    }

    private func confirmClose(_ sender: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "Keep your changes to “\(target.url.lastPathComponent)”?"
        alert.informativeText = Self.closePromptMessage
        let canSave = paneState.isStandardSaveEnabled
        if canSave { alert.addButton(withTitle: "Save") }
        alert.addButton(withTitle: "Keep a Copy")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let response = alert.runModal()
        let saveFirst = canSave && response == .alertFirstButtonReturn
        guard saveFirst || response == (canSave ? .alertSecondButtonReturn : .alertFirstButtonReturn) else { return }
        busy = true
        Task {
            defer { busy = false }
            if saveFirst {
                guard case .saved = await session.save(), !session.hasUnsavedChanges else { return }
            }
            if await session.close() { sender.close() }
        }
    }

    func windowWillClose(_ notification: Notification) {
        if owner?.key === self { owner?.key = nil }
        owner?.windows[target.url] = nil
        window?.contentView = nil
        window = nil
    }

    func updateEditedIndicator() {
        window?.isDocumentEdited = session.hasUnsavedChanges
    }

    func find(_ action: NSTextFinder.Action = .showFindInterface) {
        if !session.isOpen, document.canRenderRichMarkdown {
            switch action {
            case .nextMatch: readerFind.next()
            case .previousMatch: readerFind.previous()
            default:
                readerFind.isPresented = true
                readerFind.recompute()
            }
            return
        }
        func textView(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView { return text }
            for child in view.subviews {
                if let text = textView(in: child) { return text }
            }
            return nil
        }
        guard let content = window?.contentView, let view = textView(in: content) else { return }
        view.usesFindBar = true
        let request = NSMenuItem()
        request.tag = Int(action.rawValue)
        view.performFindPanelAction(request)
    }

    func jump(_ heading: String) {
        guard !session.isOpen else { return }
        if heading.isEmpty {
            destination = .characterOffset(0)
        } else if let match = RenderedMarkdownDocument.resolveHeading(heading, in: document.outline, outline: { $0 }) {
            destination = .headingID(match.id)
        } else {
            notice = AppStore.missingHeadingMessage(heading, hasOutline: !document.outline.isEmpty)
            return
        }
        notice = nil
        revision += 1
    }

    func handleLinkTap(_ target: String, openExternal: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        if target.hasPrefix("#") {
            let fragment = String(target.dropFirst())
            jump(fragment.removingPercentEncoding ?? fragment)
        } else if store.enqueueNoteLink(target) {
            return
        } else if let url = AppStore.externalLinkURL(target) {
            notice = openExternal(url) ? nil : "Your Mac couldn’t open this link. Check that you have an app that can open it."
        } else {
            notice = "This window can’t open that link. To follow links between notes, add their folder as a library."
        }
    }

    private var returnToReaderMessage: String {
        if session.hasActiveConflict {
            return "Compare your changes with the saved file before returning to the reader."
        }
        if session.hasUnsavedChanges {
            return session.paneState.isStandardSaveEnabled
                ? "Save your changes to return to the reader."
                : "Finish editing or keep your changes before returning to the reader."
        }
        return "Switch to the reader to jump to a heading."
    }

    func follow(_ heading: NoteLink.Heading?) {
        guard let heading else { return }
        if session.isOpen {
            notice = returnToReaderMessage
            return
        }
        let matches = document.outline.filter { $0.title == heading.title }
        guard let index = heading.matchIndex(in: matches.count) else {
            notice = matches.isEmpty
                ? AppStore.missingHeadingMessage(heading.title, hasOutline: !document.outline.isEmpty)
                : "This heading repeats or has changed. Choose a section in the outline."
            return
        }
        destination = .headingID(matches[index].id)
        revision += 1
    }

    func reopen(_ heading: NoteLink.Heading?) async throws {
        owner?.present(self)
        if session.isOpen { _ = await session.refreshFromDisk() }
        else { try await reload() }
        follow(heading)
    }

    private func reload() async throws {
        let loaded = try await Task.detached(priority: .userInitiated) { [target] in try target.load() }.value
        try Task.checkCancellation()
        // Heading IDs include the index, which can shift during an edit.
        if loaded.contentRevision != document.contentRevision, case .headingID(let id) = destination {
            destination = document.outline.first { $0.id == id }.flatMap { original in
                let before = document.outline.filter { $0.title == original.title }
                let after = loaded.outline.filter { $0.title == original.title }
                if before.count == 1, after.count == 1 { return .headingID(after[0].id) }
                let path = after.filter { $0.headingPath == original.headingPath }
                guard path.count == 1, before.filter({ $0.headingPath == original.headingPath }).count == 1 else { return nil }
                return .headingID(path[0].id)
            }
        }
        document = loaded
        notice = nil
    }

    func edit() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        notice = nil
        switch await session.open(document: document, in: target.scope) {
        case .opened: readerFind.close()
        case .rejected(let reason): notice = reason.userFacingMessage
        case .superseded: break
        }
    }

    func read() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        await session.flushAutosave()
        guard !session.hasUnsavedChanges else {
            notice = returnToReaderMessage
            return
        }
        do {
            try await reload()
            hasPrivateDraft = session.hasRecoverableDraft
            if await session.close() { folds.refresh(document) }
        } catch { notice = error.localizedDescription }
    }

    func save() {
        guard paneState.isStandardSaveEnabled else { return }
        notice = nil
        Task { _ = await session.save() }
    }

    var actions: EditorPaneActions {
        EditorPaneActions(
            onSave: save,
            onReturnToReader: { _ in Task { await self.read() } },
            onRecoverDraft: { Task { _ = await self.session.recoverDraft() } },
            onDiscardDraft: { Task { _ = await self.session.discardDraft() } },
            onSaveAfterConflictReview: { Task { _ = await self.session.saveAfterConflictReview() } },
            onUseDiskVersion: { Task { _ = await self.session.useDiskVersion() } },
            onDismissStatusMessage: session.dismissStatusMessage
        )
    }
}

struct MarkdownFileView: View {
    let file: MarkdownWindow
    @State private var width: CGFloat = 720
    @State private var rendered: RenderedMarkdownDocument?
    @State private var binding: AppStore.RenderedDocumentBinding?

    private struct RenderKey: Equatable {
        let theme: ResolvedThemeSnapshot
        let revision: String
        let width: CGFloat
    }

    var body: some View {
        let session = file.session
        let document = file.document
        let theme = file.store.themes.usualThemeSnapshot
        let key = RenderKey(theme: theme, revision: document.contentRevision, width: min(width, theme.typography.layoutWidth))
        VStack(spacing: 0) {
            if let notice = file.notice {
                HStack {
                    Text(notice)
                    Spacer()
                    Button("Dismiss") { file.notice = nil }
                }.padding()
            }
            if session.isOpen {
                EditorPane(
                    text: Binding(get: { session.text }, set: { session.updateText($0) }),
                    selection: Binding(get: { session.selection }, set: { session.updateSelection($0) }),
                    state: file.paneState, themeSnapshot: theme, actions: file.actions, standalone: true
                )
                .environment(\.completionSource, .buffer)
            } else {
                HStack {
                    Label(document.fileURL.lastPathComponent, systemImage: "doc.text").lineLimit(1)
                    Spacer()
                    if !document.outline.isEmpty {
                        Menu("Outline", systemImage: "list.bullet.indent") {
                            ForEach(document.outline) { item in
                                Button(item.title) {
                                    file.destination = .headingID(item.id)
                                    file.revision += 1
                                }
                            }
                        }.fixedSize()
                    }
                    Button(file.hasPrivateDraft ? "Review Changes" : "Edit", systemImage: "pencil") { Task { await file.edit() } }
                        .disabled(document.isTruncatedExcerpt || document.fallbackReason == .invalidUTF8)
                }.padding(.horizontal).padding(.vertical, 10)
                Divider()
                if let reason = document.fallbackReason {
                    Text(reason.bannerMessage(for: .markdown, isTruncatedExcerpt: document.isTruncatedExcerpt)).padding()
                }
                if file.readerFind.isPresented {
                    ReaderFindBar(find: file.readerFind, colors: theme.colors, readerContainerWidth: width)
                }
                SelectableReaderView(
                    documentID: document.id, documentURL: document.fileURL,
                    renderedDocument: binding?.contentRevision == key.revision ? rendered : nil,
                    renderedDocumentBinding: binding, sourceText: document.sourceText,
                    sourceRevision: document.contentRevision, documentFormat: .markdown,
                    isSourceMode: document.forcesSourceFallback, themeSnapshot: theme,
                    foldState: file.folds,
                    findMatches: file.readerFind.matches, activeFindMatchIndex: file.readerFind.currentIndex, findRevision: file.readerFind.revision,
                    scrollTarget: file.destination, scrollRequestRevision: file.revision,
                    passageSelectionController: nil, mermaidSnapshotService: nil,
                    onContentWidthChange: { if abs(width - $0) > 8 { width = $0 } },
                    onReadingPositionChange: { _, _ in },
                    onLinkTap: { file.handleLinkTap($0) }
                ).task(id: key) {
                    guard let ast = document.parsedDocument else { return }
                    let result = await Task.detached(priority: .userInitiated) {
                        await MarkdownDocumentRenderer.render(document: ast, outline: document.outline, snapshot: theme, contentWidth: key.width)
                    }.value
                    guard !Task.isCancelled else { return }
                    rendered = result
                    let text = result.attributedString.string
                    let changed = file.readerFind.searchableText() != text
                    file.readerFind.searchableText = { text }
                    if changed, file.readerFind.isPresented { file.readerFind.recompute() }
                    file.folds.readerReady(document)
                    binding = AppStore.RenderedDocumentBinding(documentID: document.id, contentRevision: key.revision, attributedStringID: ObjectIdentifier(result.attributedString))
                }
            }
        }
        .onChange(of: session.hasUnsavedChanges) { file.updateEditedIndicator() }
        .disabled(file.busy || file.owner?.quitting == true)
        .frame(minWidth: 540, minHeight: 360)
        .background(theme.colors.windowBackground.swiftUIColor)
        .preferredColorScheme(file.store.themes.usualColorScheme)
    }
}
