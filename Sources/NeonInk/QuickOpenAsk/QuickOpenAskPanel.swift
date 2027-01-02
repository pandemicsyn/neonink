import Accessibility
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI

/// Sending requires ⌘↩ or Ask. Opening a draft never starts an agent.
struct QuickOpenAskPanel: View {
    let session: AskSession
    let inspector: Bool
    @State private var recording = false
    @State private var reviewing = false
    @State private var restoring = false
    @State private var appended: DocumentID?
    @State private var insertion: CommandDestination?
    @State private var operation: Edit?
    @State private var refining = false
    @State private var expanded = Set<DocumentID>()
    @FocusState private var focused: Bool
    let back: () -> Void
    let dismiss: () -> Void
    let openWritingSettings: () -> Void
    var openAgentSettings: (() -> Void)?

    private enum Edit: Hashable { case preview, append }

    private var store: AppStore { session.store }
    private var muted: Color { store.activeColors.mutedText.swiftUIColor }
    private var emptyQuestion: Bool { session.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var scope: AskAgentScope? { AskAgentScope(store) }
    private var noModel: Bool { session.answer == nil && !session.manual && scope == nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(inspector ? "Show Note" : "Back", systemImage: inspector ? "sidebar.right" : "chevron.left", action: goBack)
                    .labelStyle(.iconOnly).buttonStyle(.plain).help(inspector ? "Hide Ask (Esc)" : "Back (Esc)")
                    .keyboardShortcut(recording || inspector ? nil : .cancelAction)
                Text(insertion == nil ? "Ask My Notes" : "Add answer to note")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if session.parkedDraft != nil, session.pendingQuestion == nil, !recording, insertion == nil {
                    Button("Previous Draft", systemImage: "arrow.counterclockwise") {
                        if session.hasAnswers { restoring = true } else { session.restoreDraft() }
                    }
                    .labelStyle(.iconOnly).help("Restore the previous draft").disabled(session.busy)
                }
                if session.origin != nil, !recording {
                    Button("Return", systemImage: "arrow.uturn.backward", action: session.returnToReading)
                        .help("Return to the original paragraph")
                }
                if !recording, !inspector, !noModel, !session.busy {
                    Button("Writing Settings", systemImage: "gearshape", action: openWritingSettings)
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("Writing Settings")
                }
                Button("End Conversation", systemImage: "xmark.circle.fill") { session.closeConversation(); dismiss() }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(muted).help("End conversation and discard the draft")
            }.padding(16).disabled(operation != nil)
            Divider()
            if recording, !inspector {
                voice
            } else if let pending = session.pendingQuestion {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Replace your draft?").font(.headline)
                    Text(verbatim: session.question).lineLimit(3)
                    Text("New question").foregroundStyle(muted)
                    Text(verbatim: pending).lineLimit(3)
                    HStack {
                        Button("Keep Draft") { session.resolveDraft(replace: false) }
                        Button("Replace Draft") { session.resolveDraft(replace: true) }
                    }
                }.padding(16)
            } else if let answer = session.answer {
                response(answer)
            } else if noModel {
                setup
            } else {
                compose
            }
            if let notice = session.notice {
                Text(verbatim: notice).font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .frame(height: inspector || noModel ? nil : 454)
        .frame(maxWidth: .infinity, maxHeight: inspector ? .infinity : nil, alignment: .top)
        .background(store.activeColors.windowBackground.swiftUIColor)
        .simultaneousGesture(TapGesture().onEnded { session.touch() })
        .interactiveDismissDisabled(operation != nil)
        .task {
            session.checkScope()
            await Task.yield()
            if !inspector, !session.busy { focused = true }
        }
        .sheet(isPresented: Binding(get: { inspector && recording }, set: { recording = $0 })) {
            voice.frame(width: 380)
        }
        .background {
            if inspector, !recording, operation == nil {
                AskEscapeHandler(busy: session.busy, escape: goBack)
            }
        }
        .onExitCommand { if !recording, !reviewing, !restoring, operation == nil { goBack() } }
        .onChange(of: scope) { session.checkScope() }
        .onChange(of: session.configuration) {
            insertion = nil
            operation = nil
            recording = false
        }
        .alert("Restore the previous draft?", isPresented: $restoring) {
            Button("Cancel", role: .cancel) {}
            Button("Restore Draft", role: .destructive) { session.restoreDraft() }
        } message: { Text("This clears the answers in this conversation.") }
        .sheet(isPresented: $reviewing, onDismiss: finishReview) {
            if let answer = session.answer, let configuration = session.configuration {
                AskReview(session: session, answer: answer, configuration: configuration) {
                    appended = store.currentDocumentID
                }
            }
        }
        .onChange(of: session.answer) { if session.answer == nil { reviewing = false } }
        .task(id: operation) { if let operation { await edit(operation) } }
        .onChange(of: session.busy) {
            if !inspector, !session.busy, session.answer == nil { focused = true }
        }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice).post() }
        }
        .onDisappear {
            if !inspector, session.surface == .sheet { session.hide() }
        }
    }

    private var voice: some View {
        QuickOpenVoiceCapture(store: store, commandName: "Dictate a question", cancel: { recording = false }) { text in
            guard store.askSession === session else { return }
            session.dictate(text)
            recording = false
            focused = true
        }
    }

    private func finishReview() {
        guard let appended else { return }
        self.appended = nil
        session.hide()
        dismiss()
        if inspector, store.currentDocumentID == appended, let view = store.sourceEditor.readingPosition.view,
           !view.isHiddenOrHasHiddenAncestor {
            view.window?.makeFirstResponder(view)
        }
    }

    private func goBack() {
        if recording { recording = false }
        else if insertion != nil { insertion = nil }
        else if inspector, store.readerContainerWidth < 760 {
            session.cancel()
            session.surface = .note
        } else {
            session.hide()
            back()
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !emptyQuestion {
                Text(verbatim: session.question).font(.title3).lineLimit(3).textSelection(.enabled)
            }
            Text("In Writing settings, choose a model and enable a library for Questions and Rewrites. OpenRouter needs a model that supports tools. For Claude Code or Codex, turn on the server in Agents, share the same library and choose Save Sign-In under Command Line.")
                .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                if let openAgentSettings { Button("Agent Settings", action: openAgentSettings) }
                Button("Open Writing Settings", action: openWritingSettings).buttonStyle(.borderedProminent)
            }
        }.padding(18)
    }

    private var compose: some View {
        @Bindable var model = session
        return VStack(spacing: 0) {
            HStack {
                TextField(session.previous == nil ? "What would you like to know?" : "Ask a follow-up…",
                          text: $model.question, axis: .vertical)
                    .textFieldStyle(.plain).font(.title3).lineLimit(1...3).focused($focused)
                    .onSubmit { if session.manual, !session.reuseSources, !session.busy { session.refresh() } }
                Button("Dictate Question", systemImage: "mic") { recording = true }
                    .labelStyle(.iconOnly).help("Dictate on this Mac").buttonStyle(.plain).disabled(session.busy)
            }.padding(16).disabled(session.sending)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let command = session.recipe {
                        Text(verbatim: command.name).font(.headline)
                        Text(verbatim: command.instructions).textSelection(.enabled)
                        Text("These instructions go with your question.").font(.callout).foregroundStyle(muted)
                        Divider()
                    }
                    earlierAnswers
                    if !session.hasAnswers, !session.busy {
                        Toggle("Choose passages myself", isOn: $model.manual)
                    }
                    if !session.manual, let scope {
                        Label("Read only", systemImage: "lock").font(.headline)
                        Text("Your agent can search and read these libraries. Your provider receives your question and the notes the agent retrieves.")
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(scope.libraries.keys.sorted(), id: \.self) { id in
                            Label(scope.libraries[id] ?? "", systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        }
                        if let current = scope.context(store) {
                            Text("Your agent also receives the open note’s path (\(current.relativePath)) and library ID.")
                                .font(.callout).foregroundStyle(muted)
                        }
                    } else if session.manual, let config = session.configuration {
                        let names = store.libraries.filter { config.libraryIDs.contains($0.id) }.map { store.libraryLabel(for: $0.id) }
                        HStack {
                            if session.canReuseSources {
                                Toggle("Use the same passages", isOn: $model.reuseSources)
                            } else {
                                Label(session.currentOnly ? "This note" : names.joined(separator: ", "), systemImage: "books.vertical")
                                    .lineLimit(1).truncationMode(.middle).foregroundStyle(muted)
                                    .help(names.joined(separator: "\n"))
                            }
                            Spacer()
                            if !session.reuseSources {
                                Button(refining ? "Hide Filters" : "Show Filters", systemImage: "line.3.horizontal.decrease") { refining.toggle() }
                                    .buttonStyle(.plain)
                            }
                        }.font(.callout)
                        if refining, !session.reuseSources {
                            HStack {
                                TextField("Find these words instead", text: $model.keywords)
                                    .onSubmit { session.refresh() }
                                Toggle("Only this note", isOn: $model.currentOnly)
                                    .disabled(store.currentDocumentID == nil)
                            }
                        }
                        if session.needsRefresh {
                            if !session.busy {
                                Text(emptyQuestion ? "Ask a question to find passages in your saved notes." : "Find passages on this Mac, then choose which ones to send.")
                                    .foregroundStyle(muted)
                            }
                        } else if session.excerpts.isEmpty, !session.busy {
                            Text("No matching passages. Try other words, or check which libraries are turned on in Writing settings.")
                        } else {
                            if let previous = session.previous, previous.sources == session.selected {
                                Toggle("Send the previous answer too", isOn: $model.includePrevious)
                                DisclosureGroup("Previous answer") {
                                    Text(verbatim: previous.text).textSelection(.enabled)
                                }
                            }
                            ForEach(session.excerpts) { source in
                                if source.id != session.excerpts.first?.id { Divider() }
                                excerpt(source)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }.disabled(session.busy)
            Divider()
            footer
        }
    }

    @ViewBuilder private var footer: some View {
        if let activity = session.activity {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ProgressView().controlSize(.small)
                    switch activity {
                    case .searching: Text("Looking through your notes on this Mac…")
                    case .asking: Text(session.manual ? "Waiting for an answer…" : session.progress)
                    }
                    Spacer()
                    Button("Stop") { session.cancel() }
                }
                if case let .asking(usageNotice) = activity {
                    Text(verbatim: usageNotice).font(.callout).foregroundStyle(muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }.padding(16)
        } else if !session.manual, let config = session.configuration {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: "\(config.serviceName) · \(config.modelName)").font(.headline).lineLimit(2)
                    Spacer()
                    Button("Ask") { if !QuickOpenSheet.repeatingKey { session.askAgent() } }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(inspector && !focused ? nil : KeyboardShortcut(.return, modifiers: .command))
                        .disabled(emptyQuestion || scope == nil || session.requestText.utf8.count > 12000)
                }
                if session.requestText.utf8.count > 12000 { Text("Shorten your question or the saved instructions.") }
                Text(verbatim: config.usageNotice).font(.callout).foregroundStyle(muted)
            }.padding(16)
        } else if session.needsRefresh || session.excerpts.isEmpty {
            HStack {
                Label("Search stays on this Mac", systemImage: "laptopcomputer").font(.callout).foregroundStyle(muted)
                Spacer()
                Button("Choose Passages") { if !QuickOpenSheet.repeatingKey { session.refresh() } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(inspector ? nil : .defaultAction)
                    .disabled(emptyQuestion)
            }.padding(16)
        } else if let config = session.configuration {
            let count = session.selected.count
            let pieces = count == 1 ? "1 passage" : "\(count) passages"
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(verbatim: "\(config.serviceName) · \(config.modelName)")
                        .font(.headline).lineLimit(2).help(config.modelName)
                    Spacer()
                    Button("Find Passages Again", systemImage: "arrow.clockwise") { session.refresh() }
                        .labelStyle(.iconOnly).help(inspector ? "Find passages again" : "Find passages again (⌘R)").buttonStyle(.plain).keyboardShortcut(inspector ? nil : KeyboardShortcut("r"))
                    Button("Ask") { if !QuickOpenSheet.repeatingKey { session.send() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut(inspector && !focused ? nil : KeyboardShortcut(.return, modifiers: .command))
                        .help(inspector && !focused ? "Send question" : "Send question (⌘↩)").disabled(session.submission == nil)
                        .accessibilityHint(session.includePrevious
                            ? "Sends your question, the previous answer and \(pieces) to \(config.serviceName)."
                            : "Sends your question and \(pieces) to \(config.serviceName).")
                }
                if session.requestText.utf8.count > 4000 {
                    Text(session.recipe == nil ? "Shorten your question to ask again." : "Shorten your question or the saved instructions.")
                } else if count == 0 {
                    Text("Choose at least one passage to send.")
                } else {
                    Text(session.includePrevious ? "Send your question, the previous answer and the full text of \(pieces)." :
                        "Send your question and the full text of \(pieces).")
                }
                Text(verbatim: config.usageNotice).foregroundStyle(muted)
            }.font(.callout).padding(16)
        }
    }

    private func excerpt(_ source: AskExcerpt) -> some View {
        let included = !session.excluded.contains(source.id)
        let open = expanded.contains(source.id)
        let fullName = source.fullName
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { !session.excluded.contains(source.id) }, set: { enabled in
                    session.includePrevious = false
                    if enabled { session.excluded.remove(source.id) } else { session.excluded.insert(source.id) }
                })) {
                    Text(verbatim: source.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                }.accessibilityLabel(Text(verbatim: fullName)).help(fullName).layoutPriority(1)
                Text(verbatim: source.folder).font(.callout).foregroundStyle(muted).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button(open ? "Show Less" : "Full Passage") {
                    if open { expanded.remove(source.id) } else { expanded.insert(source.id) }
                }.buttonStyle(.link).font(.callout).fixedSize()
                    .accessibilityLabel((open ? "Collapse " : "Show full passage from ") + fullName)
            }
            Text(verbatim: open ? source.text : source.summary)
                .textSelection(.enabled).lineLimit(open ? nil : 2)
                .foregroundStyle(included ? store.activeColors.text.swiftUIColor : muted)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 20)
        }
    }

    private var earlierAnswers: some View {
        ForEach(session.history) { turn in
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    evidence(turn.answer)
                }.padding(.vertical, 8)
            } label: {
                Text(verbatim: turn.question).fontWeight(.medium).lineLimit(2)
            }
            Divider()
        }
    }

    @ViewBuilder private func evidence(_ answer: AskAnswer) -> some View {
        Text(verbatim: answer.text).textSelection(.enabled)
        if answer.citations.isEmpty {
            Text("This answer doesn’t cite your notes. Check it before you use it, or ask a more specific question.").foregroundStyle(muted)
        } else {
            Divider()
            ForEach(answer.citations, id: \.self) { number in
                let source = answer.sources[number - 1]
                Button {
                    session.open(source)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(verbatim: "[\(number)] \(source.title)")
                                .fontWeight(.medium).foregroundStyle(store.activeColors.accent.swiftUIColor)
                                .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                            Text(verbatim: source.folder).font(.callout).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Image(systemName: "arrow.up.right").font(.callout)
                        }
                        Text(verbatim: source.summary).multilineTextAlignment(.leading).lineLimit(2)
                    }.foregroundStyle(muted).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Open \(source.fullName)")
                .accessibilityLabel(Text(verbatim: "[\(number)] \(source.fullName)"))
                .accessibilityValue(Text(verbatim: source.summary)).accessibilityHint("Open this passage in the note.")
                .accessibilityAddTraits(.isLink)
            }
        }
    }

    private func response(_ answer: AskAnswer) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let insertion {
                        Text(verbatim: "\(store.libraryLabel(for: insertion.id.libraryID)) / \(insertion.id.relativePath)")
                            .font(.headline).lineLimit(2).truncationMode(.middle)
                        Text(verbatim: insertion.addition(answer.markdown) ?? "").font(.body.monospaced()).textSelection(.enabled)
                    } else {
                        earlierAnswers
                        Text(verbatim: session.question).font(.headline)
                        evidence(answer)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            Divider()
            HStack {
                if operation != nil { ProgressView().controlSize(.small) }
                if insertion != nil {
                    Text("You can undo this in the editor.").font(.callout).foregroundStyle(muted)
                    Spacer()
                    Button("Cancel") { insertion = nil }
                    Button("Add Answer") {
                        if !QuickOpenSheet.repeatingKey, operation == nil { operation = .append }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(inspector ? nil : .defaultAction)
                } else {
                    Button("Copy Markdown", systemImage: "doc.on.doc") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        session.notice = board.setString(answer.markdown, forType: .string) ? "Answer copied." : "Couldn’t copy the answer. Select the text and press ⌘C."
                    }
                    .labelStyle(.iconOnly).help("Copy Markdown")
                    if CommandSelection(store) != nil, session.recipe == nil {
                        Menu("Add to Note…") {
                            Button("Current Note…") { if operation == nil { operation = .preview } }
                            Button("Choose Note and Photo…") { reviewing = true }
                        }.fixedSize()
                    } else {
                        Button("Add to Note…") { reviewing = true }
                    }
                    Spacer()
                    Button(inspector ? "Follow Up" : "Ask a Follow-up") {
                        refining = false
                        session.followUp()
                        focused = true
                    }.buttonStyle(.borderedProminent)
                }
            }.padding(16)
        }.disabled(operation != nil)
    }

    private func edit(_ step: Edit) async {
        defer { operation = nil }
        session.notice = nil
        guard let answer = session.answer else { return }
        let changed = "A source changed or is no longer available. Ask again to use the latest passages."
        guard answer.sources.allSatisfy(session.current) else {
            insertion = nil
            session.notice = changed
            return
        }
        do {
            switch step {
            case .preview:
                guard let origin = CommandSelection(store) else { throw CommandDestination.Failure.editor }
                let destination = try await CommandDestination.preview(origin.id, in: store, origin: origin)
                try Task.checkCancellation()
                guard origin.matches(store), session.answer == answer else { throw CommandDestination.Failure.changed }
                insertion = destination
            case .append:
                guard let insertion, insertion.selection != nil else { throw CommandDestination.Failure.editor }
                try await insertion.append(answer.markdown, in: store) {
                    store.askSession === session && session.answer == answer && answer.sources.allSatisfy(session.current)
                }
                dismiss()
            }
        } catch is CancellationError {
        } catch {
            insertion = nil
            session.notice = answer.sources.allSatisfy(session.current) ? error.localizedDescription : changed
        }
    }
}

/// A citation can leave focus in the reader. Give Escape to an active Ask
/// request, but leave other text fields, sheets and marked text alone.
private struct AskEscapeHandler: NSViewRepresentable {
    let busy: Bool
    let escape: () -> Void

    final class Probe: NSView {
        var handle: ((NSEvent) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
                guard let self, let window, event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                      event.keyCode == 53, !event.isARepeat,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      handle?(event) == true else { return event }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.handle = { event in
            if let text = event.window?.firstResponder as? NSTextView, text.isEditable {
                guard !text.hasMarkedText(), busy else { return false }
            }
            escape()
            return true
        }
    }
}
