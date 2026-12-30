import NeonInkCore
import NeonInkKit
import SwiftUI

struct QuickOpenComposePanel: View {
    let store: AppStore
    let action: QuickOpenComposition
    let back: () -> Void
    let dismiss: () -> Void
    let openWritingSettings: () -> Void

    @State private var transcript: String?
    @State private var material: QuickOpenMaterial?
    @State private var format = QuickOpenFormat.original
    @State private var instruction = ""
    @State private var grantID: UUID?
    @State private var output: String?
    @State private var choices = QuickOpenReviewChoices()
    @State private var stale = false
    @State private var captured = false
    @State private var error: String?
    @State private var send: Send?
    @State private var attempt = 0
    private enum Exit { case back, close, settings, quit }
    @State private var pendingExit: Exit?

    private func leave(_ exit: Exit) {
        if transcript != nil {
            pendingExit = exit
        } else {
            finish(exit)
        }
    }

    private func finish(_ exit: Exit) {
        switch exit {
        case .back: back()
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
            if action == .memo, transcript == nil {
                QuickOpenVoiceCapture(store: store, cancel: back) { words in
                    store.hasQuickOpenTranscript = true
                    transcript = words
                }
            } else if let material {
                if let output {
                    QuickOpenCompositionResult(store: store, material: material, format: format, output: output,
                                               choices: $choices, refresh: recapture,
                                               back: { self.output = nil }, cancel: { leave(.close) }, dismiss: dismiss)
                } else {
                    prepare(material)
                }
            } else {
                VStack(spacing: 16) {
                    if let error {
                        Text(error).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Button("Back") { leave(.back) }.keyboardShortcut(.cancelAction)
                            Button("Try Again") { if !QuickOpenSheet.repeatingKey { attempt += 1 } }.keyboardShortcut(.defaultAction)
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
        .interactiveDismissDisabled(transcript != nil || send != nil)
        // AppKit otherwise dismisses this sheet before asking the delegate.
        .presentationPreventsAppTermination(action == .memo ? true : nil)
        .onDisappear { store.hasQuickOpenTranscript = false }
        .onChange(of: store.quickOpenQuitRequest) {
            if transcript != nil { pendingExit = .quit }
        }
        .alert("Discard this transcript?", isPresented: Binding(get: { pendingExit != nil }, set: { if !$0 { pendingExit = nil } }), presenting: pendingExit) { exit in
            Button("Keep Working", role: .cancel) {}
            Button("Keep Draft") {
                guard let transcript else { return }
                do {
                    try QuickOpenCreation.keepDraft(transcript, in: store)
                    if exit == .settings || exit == .quit { finish(exit) } else { dismiss() }
                } catch {
                    self.output = nil
                    self.error = error.localizedDescription
                }
            }
            Button(exit == .quit ? "Discard & Quit" : "Discard", role: .destructive) { finish(exit) }
        } message: { _ in
            Text("Keep your words in a private draft on this Mac, or discard them.")
        }
        .task(id: send?.id) { if let send, let material { await submit(send, material: material) } }
    }

    private func recapture() {
        // A changed selection needs a fresh review and explicit request.
        // A fresh transcript is independent of the append destination.
        if transcript == nil { output = nil }
        stale = false
        material = nil
        attempt += 1
    }

    private func capture() async {
        error = nil
        do {
            let input: QuickOpenMaterial.Input
            if let transcript {
                input = .dictation(transcript)
            } else {
                input = .text(try QuickOpenTextInput.capture(.selection, in: store))
            }
            let snapshot = try await QuickOpenMaterial.capture(input, in: store)
            try Task.checkCancellation()
            if !captured {
                captured = true
                switch action {
                case .checklist: format = .checklist
                case .rewrite: format = .rewrite
                case .memo: format = .original
                }
                instruction = format.instruction
            }
            let preferred = input.id?.libraryID ?? store.quickOpenCatalog.libraryID
            let allowed = eligibleLibraries
            grantID = input.id?.libraryID ?? preferred.flatMap { allowed.contains($0) ? $0 : nil } ??
                (allowed.count == 1 ? allowed.first : nil)
            material = snapshot
            if action == .checklist, format == .checklist, output == nil { previewLocal(snapshot) }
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
        guard !stale, format.needsModel, let grantID, let config = store.utilityConfiguration, config.libraryIDs.contains(grantID),
              material.input.id.map({ store.allowsUtility(for: $0) }) ?? store.suggestionService.allowsUtility(in: grantID),
              instruction.utf8.count <= 4000, !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              material.input.text.utf8.count <= UtilityRequest.transformTextLimit else { return nil }
        return Send(instruction: instruction, config: config, library: grantID)
    }

    private func prepare(_ material: QuickOpenMaterial) -> some View {
        let proposed = request(for: material)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button("Back", systemImage: "chevron.left") { leave(.back) }
                    .labelStyle(.iconOnly).buttonStyle(.plain).disabled(send != nil).keyboardShortcut(.cancelAction)
                Text(action.title).font(.headline)
                Spacer()
                if send == nil {
                    Button("Close", systemImage: "xmark.circle.fill") { leave(.close) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("Format", selection: $format) {
                        ForEach(QuickOpenFormat.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .onChange(of: format) {
                        instruction = format.instruction
                        error = nil
                    }
                    Text(transcript == nil ? "Selected text" : "Your transcript").font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(verbatim: material.input.text)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    if format.needsModel {
                        TextField("What should change?", text: $instruction, axis: .vertical)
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
            if format.needsModel {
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
                    if stale { Button("Refresh Selection", action: recapture).keyboardShortcut("r") }
                    Spacer()
                    if format.needsModel {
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
            Picker("Library access", selection: $grantID) {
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
                if material.input.id != nil {
                    Text("Only these words from \(store.libraryLabel(for: proposal.library)) and your instructions will be sent.")
                } else {
                    Text("Only this transcript and your instructions will be sent. The open note stays on your Mac.")
                }
                Text(config.usageNotice).foregroundStyle(.secondary)
            }
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        } else if instruction.utf8.count > 4000 || material.input.text.utf8.count > UtilityRequest.transformTextLimit {
            Text("Try a shorter passage or instruction. You can also choose Keep the words to use it as is.")
        } else if instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("Tell the model what to do with these words.")
        } else if material.input.id == nil, !eligibleLibraries.isEmpty, proposed == nil {
            Text("Choose a library that allows this model. You’ll choose where to save the note after the preview.")
                .foregroundStyle(.secondary)
        } else if material.input.id != nil || eligibleLibraries.isEmpty {
            let message = store.utilityConfiguration == nil
                ? "Choose a utility model in Writing settings, or use a local format."
                : "The utility model can’t use this library. Check access in Writing settings or use a local format."
            Text(message).font(.callout).foregroundStyle(.secondary)
            Button("Open Writing Settings") { leave(.settings) }
        }
    }

    private func previewLocal(_ material: QuickOpenMaterial) {
        error = nil
        let value = format == .checklist ? QuickOpenChecklist.render(material.input.checklistText) : material.input.text
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "There’s no text to use. Try another passage."
            return
        }
        showResult(value, for: material)
    }

    private func showResult(_ value: String, for material: QuickOpenMaterial) {
        if choices.suggestion == nil {
            choices.destination = material.defaultDestination(for: format, in: store)
            choices.location = store.noteDestination(for: nil)
        }
        choices.suggest(NoteBuffer.suggestion(value))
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
                error = "The note or your model access changed. Check both before trying again."
            }
        } catch {
            if !Task.isCancelled, send?.id == request.id {
                stale = material.input.id != nil && (error as? CommandDestination.Failure) == .changed
                self.error = error.localizedDescription
            }
        }
    }
}
