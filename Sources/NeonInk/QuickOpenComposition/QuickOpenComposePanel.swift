import NeonInkCore
import NeonInkKit
import SwiftUI

struct QuickOpenReviewField: View {
    let title: LocalizedStringKey
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: text).textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct QuickOpenInstructions {
    private var edits: [QuickOpenFormat: String] = [:]

    subscript(format: QuickOpenFormat) -> String {
        get { edits[format] ?? format.instruction }
        set { edits[format] = newValue }
    }
}

struct QuickOpenComposePanel: View {
    let store: AppStore
    let action: QuickOpenComposition
    let back: () -> Void
    let dismiss: () -> Void
    let openWritingSettings: () -> Void
    /// Takes precedence over the action. Leave saving and shortcuts to the host.
    var command: SavedCommand?
    var saveAs: ((SavedCommand) -> Void)?
    var editingCommand = false

    @State private var reviewedCommand: SavedCommand?
    @State private var preparingAgain = false
    @State private var destinationChanged = false
    @State private var transcript: String?
    @State private var feedback: QuickOpenFeedbackInput?
    @State private var chosenThreadID: UUID?
    @State private var material: QuickOpenMaterial?
    @State private var format = QuickOpenFormat.original
    @State private var instructions = QuickOpenInstructions()
    private var instruction: String { instructions[format] }
    @State private var grantID: UUID?
    @State private var output: String?
    @State private var outputDate = Date.now
    @State private var choices = QuickOpenReviewChoices()
    @State private var stale = false
    @State private var captured = false
    @State private var error: String?
    @State private var draftError: String?
    @State private var send: Send?
    @State private var attempt = 0
    private enum Exit { case back, close, settings, quit }
    @State private var pendingExit: Exit?

    private var dictates: Bool { command.map { $0.input == .dictation } ?? (action == .memo) }
    private var needsModel: Bool { command?.format.requiresModel ?? format.needsModel }
    private var prompt: String { command.map { $0.modelInstruction ?? "" } ?? instruction }

    private var inputTitle: LocalizedStringKey {
        if transcript != nil { return "Your transcript" }
        return switch command?.input {
        case .note: "Current note"
        default: "Selected text"
        }
    }

    private var refreshTitle: String {
        if transcript != nil { return "Refresh Preview" }
        return switch command?.input {
        case .note: "Refresh Note"
        case .feedback: "Check Feedback Again"
        default: "Refresh Selection"
        }
    }

    private func leave(_ exit: Exit) {
        guard !QuickOpenSheet.repeatingKey else { return }
        if transcript != nil {
            pendingExit = exit
        } else {
            finish(exit)
        }
    }

    private func finish(_ exit: Exit) {
        switch exit {
        case .back:
            if chosenThreadID != nil { recapture() } else { back() }
        case .close: dismiss()
        case .settings: openWritingSettings()
        case .quit:
            store.quitAfterQuickOpen = true
            dismiss()
        }
    }

    private struct Send {
        let id = UUID()
        let instruction: String
        let config: UtilityConfiguration
        let library: UUID
    }

    var body: some View {
        // Keep one owner for the transcript across the recording, prepare
        // and preview views. Swapping any of them must not clear quit protection.
        VStack(spacing: 0) {
            if dictates, transcript == nil {
                QuickOpenVoiceCapture(store: store, commandName: command?.name, cancel: back) { words in
                    store.hasQuickOpenTranscript = true
                    transcript = words
                }
            } else if let command, command.input == .feedback, feedback == nil {
                QuickOpenFeedbackChooser(store: store, title: command.name, previousChoice: chosenThreadID, back: back, cancel: dismiss) { input, showedChooser in
                    chosenThreadID = showedChooser ? input.threadID : nil
                    feedback = input
                }
            } else if let material {
                if let output, !preparingAgain {
                    QuickOpenCompositionResult(store: store, material: material, format: format, output: output,
                                               command: reviewedCommand, date: outputDate, choices: $choices,
                                               stale: $stale, destinationChanged: $destinationChanged,
                                               refreshTitle: refreshTitle, refresh: recapture,
                                               refreshDestination: refreshDestination, saveAs: saveRecipe,
                                               back: backFromResult,
                                               cancel: { leave(.close) }, dismiss: dismiss)
                } else {
                    prepare(material)
                }
            } else {
                VStack(spacing: 16) {
                    if let error {
                        Text(error).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Back") { leave(.back) }.keyboardShortcut(.cancelAction)
                            Button("Try Again") { if !QuickOpenSheet.repeatingKey { recapture() } }.keyboardShortcut(.defaultAction)
                        }
                    } else {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { leave(.back) }.keyboardShortcut(.cancelAction)
                    }
                }
                .frame(maxWidth: .infinity).padding(32)
                .task(id: attempt) { await capture() }
            }
        }
        // Disable hidden controls, leaving both transcript alerts interactive.
        .disabled(editingCommand)
        .interactiveDismissDisabled(transcript != nil || send != nil)
        // AppKit otherwise dismisses this sheet before asking the delegate.
        .presentationPreventsAppTermination(dictates ? true : nil)
        .onDisappear { store.hasQuickOpenTranscript = false }
        .onChange(of: store.quickOpenQuitRequest) {
            if transcript != nil { pendingExit = .quit }
        }
        .alert("Discard this transcript?", isPresented: Binding(get: { pendingExit != nil }, set: { if !$0 { pendingExit = nil } }), presenting: pendingExit) { exit in
            Button("Keep Working", role: .cancel) {}
            Button(exit == .quit ? "Keep Transcript & Quit" : "Keep Transcript") {
                guard let transcript else { return }
                do {
                    try QuickOpenCreation.keepDraft(transcript, in: store)
                    if exit == .settings || exit == .quit { finish(exit) } else { dismiss() }
                } catch {
                    draftError = error.localizedDescription
                }
            }
            Button(exit == .quit ? "Discard & Quit" : "Discard", role: .destructive) { finish(exit) }
        } message: { _ in
            if let transcript, let output,
               !(material?.markdown(output, format: format, command: reviewedCommand, to: choices.destination, date: outputDate) ?? output)
                   .utf8.elementsEqual(transcript.utf8) {
                Text("Keep Transcript saves only your dictated words in an unsaved note on this Mac. Choose Keep Working to keep the formatted result.")
            } else {
                Text("Keep your words in an unsaved note on this Mac, or discard them. Discarding can’t be undone.")
            }
        }
        .alert("Couldn’t keep the transcript", isPresented: Binding(get: { draftError != nil }, set: { if !$0 { draftError = nil } })) {
            Button("Keep Working", role: .cancel) {}
        } message: { Text(draftError ?? "") }
        .task(id: send?.id) { if let send, let material { await submit(send, material: material) } }
    }

    /// Hand over settings only. The host presents its editor over this preview.
    private var saveRecipe: (() -> Void)? {
        guard command == nil, let saveAs else { return nil }
        return {
            saveAs(.recipe(from: format, instruction: instruction, dictated: transcript != nil, destination: choices.destination))
        }
    }

    private func backFromResult() {
        if needsModel {
            preparingAgain = true
        } else if command != nil {
            leave(.back)
        } else {
            output = nil
        }
    }

    private func refreshDestination() async {
        guard let command = command?.refreshingPin(in: store),
              let chosen = try? await QuickOpenChosenNote.pin(command.destination, in: store),
              !Task.isCancelled else { return }
        reviewedCommand = command
        material?.chosen = chosen
    }

    private func recapture() {
        // A note or selection may have changed. Dictation only refreshes its
        // destination, so keep the result of the original transcript request.
        if transcript == nil { output = nil }
        preparingAgain = false
        destinationChanged = false
        stale = false
        feedback = nil
        material = nil
        attempt += 1
    }

    private func capture() async {
        error = nil
        do {
            let command = self.command?.refreshingPin(in: store)
            let snapshot: QuickOpenMaterial
            if let command {
                snapshot = try await QuickOpenMaterial.capture(for: command, transcript: transcript, feedback: feedback, in: store)
            } else if let transcript {
                snapshot = try await QuickOpenMaterial.capture(.dictation(transcript), in: store)
            } else {
                snapshot = try await QuickOpenMaterial.capture(.text(QuickOpenTextInput.capture(.selection, in: store)), in: store)
            }
            let input = snapshot.input
            try Task.checkCancellation()
            if let command, !needsModel, output == nil {
                // Only editor selections retain Markdown paragraph boundaries. In Read
                // mode each displayed line is already a separate block.
                let value = try await command.runLocally(text: input.text, checklistText: input.checklistText, mergeContinuations: input.canReplace)
                try Task.checkCancellation()
                showResult(value, for: snapshot)
            }
            if !captured {
                captured = true
                switch action {
                case .checklist: format = .checklist
                case .rewrite: format = .rewrite
                case .memo: format = .original
                }
            }
            reviewedCommand = command
            material = snapshot
            if let command, !command.format.requiresModel { return }
            let preferred = input.id?.libraryID ?? store.quickOpenCatalog.libraryID
            let allowed = eligibleLibraries
            grantID = input.id?.libraryID ?? preferred.flatMap { allowed.contains($0) ? $0 : nil } ??
                (allowed.count == 1 ? allowed.first : nil)
            if command == nil, action == .checklist, format == .checklist, output == nil { previewLocal(snapshot) }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private var eligibleLibraries: [UUID] {
        guard let config = store.utilityConfiguration else { return [] }
        return store.libraries.map(\.id).filter { config.libraryIDs.contains($0) && store.suggestionService.allowsUtility(in: $0) }
    }

    private func request(for material: QuickOpenMaterial) -> Send? {
        guard !stale, needsModel, let grantID, let config = store.utilityConfiguration, config.libraryIDs.contains(grantID),
              material.input.id.map({ store.allowsUtility(for: $0) }) ?? store.suggestionService.allowsUtility(in: grantID),
              prompt.utf8.count <= 4000, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              material.input.text.utf8.count <= UtilityRequest.transformTextLimit else { return nil }
        return Send(instruction: prompt, config: config, library: grantID)
    }

    private func prepare(_ material: QuickOpenMaterial) -> some View {
        let proposed = request(for: material)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button("Back", systemImage: "chevron.left") { leave(.back) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).disabled(send != nil).keyboardShortcut(.cancelAction)
                Text(verbatim: command?.name ?? action.title).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer()
                if send == nil {
                    Button("Close", systemImage: "xmark.circle.fill") { leave(.close) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if command == nil {
                        Picker("Format", selection: $format) {
                            ForEach(QuickOpenFormat.allCases, id: \.self) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .onChange(of: format) {
                            output = nil
                            error = nil
                        }
                    }
                    if case .feedback(let input) = material.input {
                        QuickOpenFeedbackComparison(input: input)
                    } else {
                        // A long note can't be sent, so don't lay all of it out.
                        let text = material.input.text
                        QuickOpenReviewField(title: inputTitle, text: text.utf8.count > UtilityRequest.transformTextLimit && command != nil
                            ? String(text.prefix(2000)) + "…" : text)
                    }
                    if let command {
                        QuickOpenReviewField(title: "Instructions", text: prompt)
                        QuickOpenReviewField(title: "Destination", text: material.chosen.map { chosen in
                            chosen.issue ?? "\(store.libraryLabel(for: chosen.id.libraryID)) / \(chosen.id.relativePath)"
                        } ?? command.destination.label)
                    } else if format.needsModel {
                        TextField("What should change?", text: Binding(get: { instruction }, set: { value in
                            if !instruction.utf8.elementsEqual(value.utf8) { output = nil }
                            instructions[format] = value
                        }), axis: .vertical)
                            .lineLimit(2...6).textFieldStyle(.roundedBorder)
                    } else {
                        Label("Stays on this Mac", systemImage: "laptopcomputer").font(.callout).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 5)
                .disabled(send != nil)
            }
            .frame(minHeight: 100, maxHeight: .infinity)
            if needsModel {
                VStack(alignment: .leading, spacing: 5) { sharing(material, proposed: proposed) }
                    .font(.callout).disabled(send != nil).frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if send != nil {
                    ProgressView().controlSize(.small)
                    Text("Waiting for a reply…").foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { send = nil }.keyboardShortcut(.cancelAction)
                } else {
                    if stale { Button(refreshTitle, action: recapture).keyboardShortcut("r") }
                    Spacer()
                    if output != nil {
                        if needsModel {
                            Button("Send Again") { if !QuickOpenSheet.repeatingKey, send == nil { send = proposed } }
                                .disabled(proposed == nil)
                        }
                        Button("Back to Result") { preparingAgain = false }
                            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    } else if needsModel {
                        Button("Send for Preview") { if !QuickOpenSheet.repeatingKey, send == nil { send = proposed } }
                            .buttonStyle(.borderedProminent).disabled(proposed == nil)
                            .keyboardShortcut(.return, modifiers: .command)
                    } else {
                        Button("Preview") { if !QuickOpenSheet.repeatingKey { previewLocal(material) } }
                            .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(18).frame(height: 438)
    }

    @ViewBuilder private func sharing(_ material: QuickOpenMaterial, proposed: Send?) -> some View {
        if material.input.id == nil, !eligibleLibraries.isEmpty {
            Picker("Allowed library", selection: $grantID) {
                Text("Choose a library…").tag(nil as UUID?)
                ForEach(eligibleLibraries, id: \.self) { id in
                    Text(verbatim: store.libraryLabel(for: id)).tag(Optional(id))
                }
            }
        }
        if let proposal = send ?? proposed {
            let config = proposal.config
            VStack(alignment: .leading, spacing: 5) {
                Label("\(config.serviceName) · \(config.modelName)", systemImage: "paperplane")
                    .font(.callout.weight(.medium))
                let library = store.libraryLabel(for: proposal.library)
                if case .feedback = material.input {
                    Text("Only the shared comment, both passages from \(library) and your instructions will be sent.")
                } else if command?.input == .note {
                    Text("The entire note from \(library), including unsaved edits, and your instructions will be sent.")
                } else if material.input.id != nil {
                    Text("Only the selected text from \(library) and your instructions will be sent.")
                } else {
                    Text("Only this transcript and the instructions above will be sent. Your notes stay on this Mac.")
                }
                Text(config.usageNotice).foregroundStyle(.secondary)
            }
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        } else if stale {
            Text("This text changed. Refresh it before you send again.")
        } else if let id = material.input.id, store.library(for: id.libraryID)?.isSample == true {
            Text(command == nil
                ? "Field Notes is a sample library. Use your own notes for rewrites, or choose Keep as is or Checklist."
                : "Field Notes is a sample library. Run this command on one of your own notes.")
                .font(.callout).foregroundStyle(.secondary)
        } else if prompt.utf8.count > 4000 {
            Text("These instructions are too long to send. Shorten them first.")
        } else if material.input.text.utf8.count > UtilityRequest.transformTextLimit {
            if command?.input == .note {
                Text("This note is too long to send. Edit the command to use selected text instead.")
            } else if dictates {
                Text(command == nil ? "This transcript is too long to send. Choose Keep as is, or record a shorter one."
                    : "This transcript is too long to send. Go back to keep the transcript or record a shorter one.")
            } else if command?.input == .feedback {
                Text("This comparison is too long to send. Open Review to compare the versions yourself.")
            } else {
                Text("This text is too long to send. Select a shorter passage.")
            }
        } else if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("Tell the model what to do with these words.")
        } else if material.input.id == nil, !eligibleLibraries.isEmpty, proposed == nil {
            Text("Choose a library this model can use. Only the transcript and instructions will be sent. You can save the result somewhere else.")
                .foregroundStyle(.secondary)
        } else if material.input.id != nil || eligibleLibraries.isEmpty {
            let message = store.utilityConfiguration == nil
                ? (command == nil ? "Set up rewrites in Writing settings, or choose a format that stays on this Mac."
                    : "Set up questions and rewrites in Writing settings to run this command.")
                : (command == nil ? "Check library access in Writing settings, or choose a format that stays on this Mac."
                    : "Check which libraries are turned on for questions and rewrites in Writing settings.")
            Text(message).font(.callout).foregroundStyle(.secondary)
            Button("Open Writing Settings") { leave(.settings) }
        }
    }

    private func previewLocal(_ material: QuickOpenMaterial) {
        error = nil
        let value = format == .checklist
            ? QuickOpenChecklist.render(material.input.checklistText, mergeContinuations: material.input.canReplace)
            : material.input.text
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "There’s no text to use. Try another passage."
            return
        }
        showResult(value, for: material)
    }

    private func showResult(_ value: String, for material: QuickOpenMaterial) {
        if choices.suggestion == nil {
            choices.destination = material.defaultDestination(for: format, command: command, in: store)
            choices.location = store.noteDestination(for: nil)
        }
        choices.suggest(NoteBuffer.suggestion(value))
        preparingAgain = false
        outputDate = .now
        output = value
    }

    private func submit(_ request: Send, material: QuickOpenMaterial) async {
        error = nil
        defer { if send?.id == request.id { send = nil } }
        do {
            let answer = try await material.transform(in: store, using: request.config, libraryID: request.library,
                                                      instruction: request.instruction) {
                !Task.isCancelled && send?.id == request.id
            }
            guard !Task.isCancelled, send?.id == request.id else { return }
            showResult(answer, for: material)
        } catch is CancellationError {
            if !Task.isCancelled, send?.id == request.id {
                stale = material.input.id != nil && (!material.input.matches(store) || material.source?.matchesDisk(in: store) == false)
                error = "The note or your Writing settings changed. Check both before you send again."
            }
        } catch {
            if !Task.isCancelled, send?.id == request.id {
                stale = material.input.id != nil && (error as? CommandDestination.Failure) == .changed
                self.error = error.localizedDescription
            }
        }
    }
}
