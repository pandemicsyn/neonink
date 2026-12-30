import Accessibility
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI

/// The local search and the request have separate actions. Even a held
/// Return key can only look for passages. Sending requires ⌘Return or Ask.
struct QuickOpenAskPanel: View {
    @State private var session: AskSession
    @State private var insertion: CommandDestination?
    @State private var operation: Edit?
    @State private var refining = false
    @State private var expanded = Set<DocumentID>()
    @FocusState private var focused: Bool
    let back: () -> Void
    let dismiss: () -> Void
    let openWritingSettings: () -> Void

    private enum Edit: Hashable { case preview, append }

    init(store: AppStore, initialQuestion: String, back: @escaping () -> Void,
         dismiss: @escaping () -> Void, openWritingSettings: @escaping () -> Void) {
        _session = State(initialValue: AskSession(store: store, question: initialQuestion))
        self.back = back
        self.dismiss = dismiss
        self.openWritingSettings = openWritingSettings
    }

    private var store: AppStore { session.store }
    private var muted: Color { store.activeColors.mutedText.swiftUIColor }
    private var emptyQuestion: Bool { session.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var noModel: Bool { session.configuration == nil && session.answer == nil && store.utilityConfiguration == nil }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("Back", systemImage: "chevron.left", action: goBack)
                    .labelStyle(.iconOnly).buttonStyle(.plain).help("Back (Esc)")
                    .keyboardShortcut(.cancelAction)
                Text(insertion == nil ? "Ask my notes" : "Add answer to note")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if !noModel, !session.busy {
                    Button("Writing Settings", systemImage: "gearshape", action: openWritingSettings)
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("Writing Settings")
                }
                Button("Close", systemImage: "xmark.circle.fill") { session.cancel(); dismiss() }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(muted).help("Close Quick Open")
            }.padding(16).disabled(operation != nil)
            Divider()
            if let answer = session.answer {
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
        .frame(height: noModel ? nil : 454)
        .interactiveDismissDisabled(operation != nil)
        .task {
            if !emptyQuestion { session.refresh() }
            await Task.yield()
            if !session.busy { focused = true }
        }
        .task(id: operation) { if let operation { await edit(operation) } }
        .onChange(of: session.busy) {
            if !session.busy, session.answer == nil { focused = true }
        }
        .onChange(of: session.notice) {
            if let notice = session.notice { AccessibilityNotification.Announcement(notice).post() }
        }
        .onDisappear { session.cancel() }
    }

    private func goBack() {
        if session.busy { session.cancel() }
        else if insertion != nil { insertion = nil }
        else { back() }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !emptyQuestion {
                Text(verbatim: session.question).font(.title3).lineLimit(3).textSelection(.enabled)
            }
            Text("Choose a utility model and the libraries you want to ask about. You’ll review the passages on your Mac before sending anything.")
                .foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Open Writing Settings", action: openWritingSettings).buttonStyle(.borderedProminent)
            }
        }.padding(18)
    }

    private var compose: some View {
        @Bindable var model = session
        return VStack(spacing: 0) {
            TextField(session.previous == nil ? "What would you like to know?" : "Ask a follow-up…",
                      text: $model.question, axis: .vertical)
                .textFieldStyle(.plain).font(.title3).lineLimit(1...3).focused($focused)
                .onSubmit { if !session.reuseSources, !session.busy { session.refresh() } }
                .padding(16).disabled(session.busy)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let config = session.configuration {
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
                                Button(refining ? "Hide Filters" : "Refine Search", systemImage: "line.3.horizontal.decrease") { refining.toggle() }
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
                            Text("No matching passages. Try another word or check library access in Writing settings.")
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
        if session.busy {
            HStack {
                ProgressView().controlSize(.small)
                Text("Working…").foregroundStyle(muted)
                Spacer()
                Button("Stop") { session.cancel() }
            }.padding(16)
        } else if session.needsRefresh || session.excerpts.isEmpty {
            HStack {
                Label("Search stays on this Mac", systemImage: "laptopcomputer").font(.callout).foregroundStyle(muted)
                Spacer()
                Button("Find Passages") { if !QuickOpenSheet.repeatingKey { session.refresh() } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(emptyQuestion)
            }.padding(16)
        } else if let config = session.configuration {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    let count = session.selected.count
                    let pieces = count == 1 ? "1 passage" : "\(count) passages"
                    Text(verbatim: "\(config.serviceName) · \(config.modelName)")
                        .font(.headline).lineLimit(2).help(config.modelName)
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") { session.refresh() }
                        .labelStyle(.iconOnly).help("Find passages again (⌘R)").buttonStyle(.plain).keyboardShortcut("r")
                    Button("Ask") { if !QuickOpenSheet.repeatingKey { session.send() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                        .help("Send question (⌘Return)").disabled(session.submission == nil)
                        .accessibilityHint("Send the question and \(pieces) to \(config.serviceName).")
                }
                let count = session.selected.count
                let pieces = count == 1 ? "1 passage" : "\(count) passages"
                if session.question.utf8.count > 4000 {
                    Text("Shorten your question to ask again.")
                } else if count == 0 {
                    Text("Choose at least one passage to send.")
                } else {
                    Text(session.includePrevious ? "Send your question, the previous answer and \(pieces) in full." :
                        "Send your question and \(pieces) in full.")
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

    private func response(_ answer: AskAnswer) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let insertion {
                        Text(verbatim: "\(store.libraryLabel(for: insertion.id.libraryID)) / \(insertion.id.relativePath)")
                            .font(.headline).lineLimit(2).truncationMode(.middle)
                        Text(verbatim: insertion.addition(answer.markdown) ?? "").font(.body.monospaced()).textSelection(.enabled)
                    } else {
                        Text(verbatim: session.question).font(.headline)
                        Text(verbatim: answer.text).textSelection(.enabled)
                        if answer.citations.isEmpty {
                            Text("No sources cited. Try asking about a different passage.").foregroundStyle(muted)
                        } else {
                            Divider()
                            ForEach(answer.citations, id: \.self) { number in
                                let source = answer.sources[number - 1]
                                Button {
                                    guard session.current(source) else {
                                        session.notice = "This source changed or is unavailable. Find the passages again."
                                        return
                                    }
                                    dismiss()
                                    if store.researchCoversReader { store.closeResearch(restore: false) }
                                    store.openSearchResult(source.passage)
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
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            Divider()
            HStack {
                if operation != nil { ProgressView().controlSize(.small) }
                if insertion != nil {
                    Text("You can undo this in the editor.").font(.callout).foregroundStyle(muted)
                    Spacer()
                    Button("Cancel") { insertion = nil }
                    Button("Append Answer") {
                        if !QuickOpenSheet.repeatingKey, operation == nil { operation = .append }
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                } else {
                    Button("Copy Markdown") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        session.notice = board.setString(answer.markdown, forType: .string) ? "Answer copied." : "Couldn’t copy the answer."
                    }
                    if CommandSelection(store) != nil {
                        Button("Add to Note…") { if operation == nil { operation = .preview } }
                    }
                    Spacer()
                    Button("Ask a Follow-up") {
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
                guard origin.matches(store) else { throw CommandDestination.Failure.changed }
                insertion = destination
            case .append:
                guard let insertion, insertion.selection != nil else { throw CommandDestination.Failure.editor }
                try await insertion.append(answer.markdown, in: store) {
                    answer.sources.allSatisfy(session.current)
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
