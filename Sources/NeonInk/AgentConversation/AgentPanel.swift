import NeonInkCore
import NeonInkKit
import SwiftUI

/// The conversation owns one provider process until the person leaves it.
/// Manual Ask, its draft and its evidence never become agent history.
struct AgentPanel: View {
    let store: AppStore
    let back: () -> Void
    @State private var choice: WritingChoice
    @State private var draft: String
    @State private var recording = false
    @State private var conversation = AgentConversation()
    @FocusState private var focused: Bool

    init(store: AppStore, question: String, back: @escaping () -> Void) {
        self.store = store
        self.back = back
        let previous = store.suggestionService.utilityChoice
        _choice = State(initialValue: previous.flatMap { $0.kind == .openRouter ? nil : $0 } ?? WritingChoice(kind: .codex))
        _draft = State(initialValue: question)
    }

    private var scope: AgentScope? { AgentScope(store) }
    private var busy: Bool { conversation.busy }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Back", systemImage: "chevron.left", action: leave)
                    .labelStyle(.iconOnly).help("End agent conversation and return to Quick Open")
                Text("Work with an Agent").font(.headline)
                Spacer()
                Menu {
                    ForEach([SuggestionServiceKind.codex, .claude], id: \.self) { kind in
                        Section(kind == .codex ? "Codex" : "Claude Code") {
                            ForEach(WritingChoice.options(kind), id: \.self) { model in
                                let option = WritingChoice(kind: kind, tool: model)
                                Button(option.name) { choice = option }
                            }
                        }
                    }
                } label: { Text(choice.recipient) }.fixedSize()
                    .disabled(conversation.started || busy)
            }
            Divider()
            if recording {
                QuickOpenVoiceCapture(store: store, commandName: "Dictate a request", cancel: { recording = false }) { text in
                    draft += (draft.isEmpty ? "" : " ") + text
                    recording = false
                    focused = true
                }
            } else if let permission = conversation.permission {
                Label("Allow this action once?", systemImage: "hand.raised").font(.headline)
                Text(verbatim: permission.name).fontWeight(.medium)
                ScrollView { Text(verbatim: permission.details).font(.callout.monospaced()).textSelection(.enabled) }
                HStack {
                    Button("Decline") { conversation.decide(false) }
                    Button("Allow Once") { conversation.decide(true) }
                }
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            if conversation.messages.isEmpty {
                                Text("Ask about your notes or describe a change.").font(.title3)
                                Text("Your agent can read shared libraries and save changes in writable ones. It can also use its configured tools, files and services outside Neon Ink. Your plan’s usage limits and charges apply.")
                                if let scope {
                                    ForEach(store.agentReachableLibraries.filter { scope.libraries[$0.id] != nil }, id: \.id) { library in
                                        HStack {
                                            Label(library.displayName, systemImage: "folder")
                                            Spacer()
                                            Text(scope.libraries[library.id] == .readWrite ? "Read & Write" : "Read Only").foregroundStyle(.secondary)
                                        }
                                    }
                                } else {
                                    Text("Turn on the server and share a library in Settings → Agents.")
                                }
                                Text("Use Save Sign-In under Agents → Command Line to connect. Going back ends this conversation. Saved changes remain.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            ForEach(conversation.messages) { turn in
                                Text(verbatim: turn.question).font(.headline).textSelection(.enabled)
                                Text(verbatim: turn.answer).textSelection(.enabled).id(turn.id)
                            }
                            if let notice = conversation.notice { Text(verbatim: notice).foregroundStyle(.secondary) }
                            if let error = conversation.error { Text(verbatim: error).foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.onChange(of: conversation.messages.count) {
                        if let id = conversation.messages.last?.id { reader.scrollTo(id, anchor: .bottom) }
                    }
                }
                Divider()
                if let id = scope?.context(store) {
                    Label(id.relativePath, systemImage: "doc").font(.caption).lineLimit(1).truncationMode(.middle)
                        .help("Your agent receives the active note’s path and library ID.")
                }
                HStack {
                    TextField("Ask a question or describe a change", text: $draft, axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...4).focused($focused).disabled(busy)
                    Button("Dictate", systemImage: "mic") { recording = true }.labelStyle(.iconOnly).disabled(busy)
                    if conversation.ended {
                        Button("New Conversation") { conversation.reset() }
                    } else if !busy {
                        Button("Send") {
                            guard let scope, !QuickOpenSheet.repeatingKey else { return }
                            conversation.send(draft, choice: choice, store: store, scope: scope)
                        }.keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
                            .disabled(scope == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.utf8.count > 12000)
                    }
                }
            }
            if busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(verbatim: conversation.activity).lineLimit(1)
                    Spacer()
                    Button("Stop") { conversation.stop() }
                }
            }
        }
        .padding(18).frame(height: 454)
        .onAppear { focused = true }
        .onChange(of: conversation.messages.count) { old, new in if new > old { draft = "" }; focused = true }
        .onChange(of: scope) { conversation.stop() }
        .onExitCommand { if !recording { leave() } }
        .onDisappear { conversation.stop() }
    }

    private func leave() {
        conversation.stop()
        back()
    }
}

@Observable @MainActor
final class AgentConversation {
    struct Turn: Identifiable {
        let id = UUID()
        let question: String
        let answer: String
    }

    struct Permission {
        let name: String
        let details: String
    }

    private(set) var messages: [Turn] = []
    private(set) var activity = ""
    private(set) var permission: Permission?
    private var decision: Bool?
    private(set) var error: String?
    private(set) var notice: String?
    var ended: Bool { !started && !messages.isEmpty }
    private var connection: AgentConnection?
    private var task: Task<Void, Never>?
    private var run = UUID()
    var busy: Bool { task != nil }
    var started: Bool { connection != nil }

    func decide(_ result: Bool) {
        guard permission != nil, decision == nil else { return }
        decision = result
        permission = nil
    }

    func reset() {
        guard ended else { return }
        messages = []
        error = nil
        notice = nil
    }

    func stop() {
        guard busy || started else { return }
        run = UUID()
        task?.cancel()
        task = nil
        permission = nil
        connection?.stop()
        connection = nil
        error = "Conversation ended. Check any changes before sending a new request."
    }

    func send(_ question: String, choice: WritingChoice, store: AppStore, scope: AgentScope) {
        send(question, connect: { try AgentConnection(choice: choice, port: scope.port, instructions: store.suggestionService.writingInstructions) }) { agent in
            let input = try AgentInstructions.input(question, document: scope.context(store))
            return try await store.usage.measure(.utility, provider: choice.kind == .codex ? "Codex" : "Claude Code") {
                try await agent.turn(input) { scope == AgentScope(store) && store.isQuickOpenPresented }
            }
        }
    }

    func send(_ question: String, connect: @escaping @MainActor () throws -> AgentConnection,
              perform: @escaping @MainActor (AgentConnection) async throws -> String) {
        guard !busy, !ended else { return }
        let id = UUID()
        run = id
        error = nil
        notice = nil
        activity = "Working…"
        task = Task { [self] in
            guard run == id, !Task.isCancelled else { return }
            defer { if run == id { task = nil; permission = nil } }
            do {
                let agent = try connection ?? connect()
                connection = agent
                agent.notice = { [weak self] message in
                    if self?.run == id { self?.notice = message }
                }
                agent.progress = { [weak self] tool in
                    guard let self, run == id else { return }
                    activity = tool.replacingOccurrences(of: "mcp__neonink_mac__", with: "").replacingOccurrences(of: "_", with: " ").capitalized
                }
                agent.approve = { [weak self, weak agent] name, details in
                    guard let self, run == id else { return false }
                    decision = nil
                    permission = Permission(name: name, details: details)
                    while run == id, decision == nil, !Task.isCancelled, agent?.closed == false {
                        try? await Task.sleep(for: .milliseconds(80))
                    }
                    return run == id && decision == true
                }
                let result = try await perform(agent)
                guard run == id else { return }
                messages.append(Turn(question: question, answer: result))
            } catch {
                guard run == id else { return }
                stop()
                let problem: String?
                if case SuggestionError.noAnswer = error {
                    problem = "The agent didn’t return an answer."
                } else {
                    problem = (error as? SuggestionError)?.voiceMessage ?? (error as? LocalizedError)?.errorDescription
                }
                self.error = (problem ?? "The agent stopped.") + " Check any saved changes before starting again."
            }
        }
    }
}
