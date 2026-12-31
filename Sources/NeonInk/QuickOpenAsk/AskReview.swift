import NeonInkCore
import NeonInkKit
import SwiftUI

/// A separate review sheet keeps the original answer and draft behind it.
/// Only the confirm action can enter the editor's undoable append path.
struct AskReview: View {
    let session: AskSession
    let answer: AskAnswer
    let configuration: UtilityConfiguration
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [DocumentID] = []
    @State private var automaticPin: SavedCommandDestination?
    @State private var target: DocumentID?
    @State private var destination: CommandDestination?
    @State private var photos: [AskPhoto] = []
    @State private var photoID: String?
    @State private var withoutPhoto = false
    @State private var links = true
    @State private var markdown = false
    @State private var revision = 0
    @State private var error: String?
    @State private var applying = false
    @State private var saving: SavedCommand?
    @State private var checked = false
    @State private var filter = ""
    private var visible: [DocumentID] {
        var matches = Array(candidates.lazy.filter { filter.isEmpty || $0.relativePath.localizedStandardContains(filter) }.prefix(60))
        if let target, !matches.contains(target), candidates.contains(target) { matches.insert(target, at: 0) }
        return matches
    }

    private var store: AppStore { session.store }
    private var photo: AskPhoto? { photos.first { $0.id == photoID } }
    private var proposal: AskAddition? {
        guard let destination, destination.id == target, photos.isEmpty || withoutPhoto || photo != nil else { return nil }
        return AskAddition(answer: answer, configuration: configuration, destination: destination, photo: photo, links: links)
    }

    private var active: Bool {
        store.askSession === session && session.answer == answer && store.utilityConfiguration == configuration
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add to Note").font(.headline).accessibilityAddTraits(.isHeader)
            if candidates.count > 60 {
                TextField("Find a destination", text: $filter).textFieldStyle(.roundedBorder)
            }
            Picker("Destination", selection: Binding(get: { target }, set: { value in
                automaticPin = nil
                target = value
            })) {
                Text("Choose a note").tag(nil as DocumentID?)
                ForEach(visible, id: \.self) { id in
                    Text(verbatim: id.relativePath).tag(Optional(id))
                }
            }
            if let destination, destination.id == target {
                Text(verbatim: store.libraryLabel(for: destination.id.libraryID) + " / " + destination.id.relativePath)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !answer.citations.isEmpty {
                        Toggle("Include source links", isOn: $links)
                    }
                    if !checked {
                        ProgressView().controlSize(.small).accessibilityLabel("Checking linked photos")
                    } else if !photos.isEmpty, photo != nil || withoutPhoto {
                        HStack {
                            Text(verbatim: photo?.path ?? "No photo").lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Change Photo…") { photoID = nil; withoutPhoto = false }
                        }
                    } else if !photos.isEmpty {
                        Text("Choose a photo").font(.subheadline.bold())
                        ScrollView(.horizontal) {
                            HStack(alignment: .top) {
                                ForEach(photos) { item in
                                    Button {
                                        withoutPhoto = false
                                        photoID = item.id
                                    } label: {
                                        VStack {
                                            Image(decorative: item.thumbnail, scale: 1)
                                                .resizable().scaledToFit().frame(width: 145, height: 95)
                                            Text(verbatim: (item.path as NSString).lastPathComponent)
                                                .lineLimit(2).truncationMode(.middle)
                                        }.frame(width: 155).padding(6)
                                    }.buttonStyle(.bordered).help(item.path)
                                        .accessibilityLabel(item.path)
                                }
                            }
                        }
                        Button("Continue Without Photo") { photoID = nil; withoutPhoto = true }
                    } else if session.recipe == nil || session.recipe?.choosePhoto == true {
                        Text("No local photos found in these notes. You can continue without a photo.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let proposal, let body = proposal.markdown, let addition = proposal.destination.addition(body) {
                        Divider()
                        Picker("Preview", selection: $markdown) {
                            Text("Preview").tag(false)
                            Text("Markdown").tag(true)
                        }.pickerStyle(.segmented).labelsHidden()
                        if markdown {
                            Text(verbatim: addition).font(.body.monospaced()).textSelection(.enabled)
                        } else {
                            HStack(alignment: .top, spacing: 16) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(verbatim: AskAddition.prose(answer)).textSelection(.enabled)
                                    if links {
                                        ForEach(answer.citations, id: \.self) { number in
                                            Label(answer.sources[number - 1].fullName, systemImage: "link").font(.callout)
                                        }
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                if let photo {
                                    Image(decorative: photo.thumbnail, scale: 1).resizable().scaledToFit()
                                        .frame(width: 138, height: 138, alignment: .top).accessibilityLabel(photo.path)
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error {
                Text(verbatim: error).fixedSize(horizontal: false, vertical: true)
                if error != AskAddition.staleSource, !candidates.isEmpty {
                    Button("Review Again") { destination = nil; revision += 1 }
                }
            }
            Divider()
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save as Command…") {
                    guard let destination, let rule = store.savedCommandDestination(for: destination.id),
                          case .chosen(_, _, let number) = rule, number == destination.identity.fileNumber else {
                        error = "Check the destination again before saving the command."
                        return
                    }
                    saving = SavedCommand(input: .question, format: .rewrite,
                                          instructions: "Write a short addition based on the chosen passages.",
                                          includeSource: links, destination: rule, choosePhoto: photo != nil)
                }.disabled(proposal == nil || error != nil || !checked)
                Spacer()
                if applying { ProgressView().controlSize(.small) }
                Button("Add to Note") {
                    guard !applying, !QuickOpenSheet.repeatingKey, proposal != nil else { return }
                    applying = true
                }.buttonStyle(.borderedProminent).disabled(proposal == nil || error != nil || !active || !checked)
            }
        }
        .padding(18).frame(width: 520, height: 510)
        .disabled(applying).interactiveDismissDisabled(applying)
        .sheet(item: $saving) { command in
            SavedCommandEditor(store: store.savedCommands, app: store, colors: store.activeColors, initial: command,
                               previewInput: store.savedCommandPreview, close: { saving = nil }, run: nil)
                .frame(width: 520, height: 490)
        }
        .task(id: revision) { await refresh() }
        .task(id: target) { await load() }
        .task(id: applying) { if applying { await apply() } }
        .onChange(of: active) { if !active { dismiss() } }
    }

    private func refresh() async {
        checked = false
        defer { if !Task.isCancelled { checked = true } }
        candidates = AskAddition.candidates(for: answer, in: store)
        photoID = nil
        withoutPhoto = false
        photos = []
        guard answer.sources.allSatisfy(session.current) else {
            candidates = []
            error = AskAddition.staleSource
            return
        }
        guard AskAddition.accepts(answer) else {
            candidates = []
            error = "Ask for plain text with numbered sources. Leave out links, paths and code."
            return
        }
        guard let first = candidates.first, let library = store.library(for: first.libraryID) else {
            error = "Choose passages from one available library to add this answer."
            return
        }
        if revision == 0, let command = session.recipe?.refreshingPin(in: store) {
            links = command.includeSource
            if case .chosen(let id, _, _) = command.destination {
                if candidates.contains(id), store.matchesSavedDestination(command.destination) {
                    automaticPin = command.destination
                    target = id
                } else {
                    error = "The saved destination is unavailable or has changed. Choose a note again."
                }
            }
        }
        if revision == 0, session.recipe == nil {
            target = AskAddition.suggestedNote(in: candidates, question: session.question)
        }
        let state = store.persistence.fileURL
        let sources = answer.sources
        let includePhotos = session.recipe == nil || session.recipe?.choosePhoto == true
        let images = includePhotos ? await AskPhoto.discover(in: library, sources: sources, state: state) : []
        guard !Task.isCancelled, active else { return }
        photos = images
        if revision > 0 { await load() }
    }

    private func load() async {
        destination = nil
        guard let target else { return }
        guard candidates.contains(target) else {
            error = "This note is unavailable. Choose another destination."
            return
        }
        error = nil
        do {
            let snapshot = try await CommandDestination.preview(target, in: store)
            try Task.checkCancellation()
            guard self.target == target else { return }
            guard snapshot.writable else { throw snapshot.hasDraft ? CommandDestination.Failure.draft : .readOnly }
            if let rule = automaticPin, case .chosen(_, _, let file) = rule,
               file != snapshot.identity.fileNumber || !store.matchesSavedDestination(rule) {
                automaticPin = nil
                self.target = nil
                error = "The saved destination changed. Choose a note again."
                return
            }
            destination = snapshot
        } catch {
            if !Task.isCancelled, self.target == target { self.error = error.localizedDescription }
        }
    }

    private func apply() async {
        defer { applying = false }
        guard active, let proposal else { return }
        do {
            try await proposal.apply(in: session)
            dismiss()
            done()
        } catch {
            destination = nil
            if !answer.sources.allSatisfy(session.current) {
                candidates = []
                photos = []
                self.error = AskAddition.staleSource
            } else if let photo, !photo.matches(proposal.destination.library) {
                self.error = "The photo changed. Review the photos again."
            } else {
                self.error = error.localizedDescription
            }
        }
    }
}
