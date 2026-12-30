import Accessibility
import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct QuickOpenDocumentPanel: View {
    let store: AppStore
    let id: DocumentID
    let back: () -> Void
    let dismiss: () -> Void
    let origin: CommandSelection?
    @State private var preview: CommandDestination?
    @State private var message: String?
    @State private var thought = ""
    private enum Exit { case back, quit }
    @State private var pendingExit: Exit?
    @State private var step = Step.inspect
    @State private var operation: Operation? = .load
    @FocusState private var composing: Bool
    private enum Step: Equatable { case inspect, compose, confirm, link(String) }
    private enum Operation { case load, copy, insert, append }

    init(store: AppStore, id: DocumentID, origin: CommandSelection?, back: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.store = store
        self.id = id
        self.back = back
        self.dismiss = dismiss
        self.origin = origin
    }

    private var colors: ThemePaletteColors { store.activeColors }
    private var item: DocumentItem? {
        let snapshot = store.latestSnapshotsByLibrary[id.libraryID]
        return snapshot?.documents[id]?.item ?? snapshot?.cloudDocuments[id]
    }

    private var offline: Bool { store.offlineLibraryIDs.contains(id.libraryID) || store.library(for: id.libraryID) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button { goBack() } label: { Label("Back", systemImage: "chevron.left") }
                    .labelStyle(.iconOnly).buttonStyle(.plain).frame(width: 28, height: 28).help("Back (Esc)")
                    .keyboardShortcut(.cancelAction)
                VStack(alignment: .leading, spacing: 3) {
                    Text(id.fileName).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(verbatim: store.displayLocation(id)).font(.callout)
                        .foregroundStyle(colors.mutedText.swiftUIColor).textSelection(.enabled)
                }.lineLimit(1).truncationMode(.middle)
                Spacer()
                if operation != nil { ProgressView().controlSize(.small).accessibilityLabel("Checking file") }
                if step == .inspect {
                    Button("Show in Finder", systemImage: "folder") { store.revealInFinder(id) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("Show in Finder (⌘↩)")
                        .keyboardShortcut(.return, modifiers: .command).disabled(offline)
                }
                if step == .inspect, operation == nil {
                    Button { operation = .load } label: { Label("Refresh Preview", systemImage: "arrow.clockwise") }
                        .labelStyle(.iconOnly).buttonStyle(.plain).help("Refresh preview (⌘R)").keyboardShortcut("r")
                }
            }.padding(16)
            Divider()
            switch step {
            case .inspect: inspection
            case .compose, .confirm: addition
            case let .link(markdown): insertion(markdown)
            }
            if let message {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16).padding(.bottom, 12)
            }
            Divider()
            HStack {
                if step == .inspect {
                    if let preview, preview.link != nil, !offline {
                        ViewThatFits(in: .horizontal) {
                            noteActions(preview).fixedSize()
                            noteActions(preview).labelStyle(.iconOnly)
                        }
                    }
                    Spacer()
                    Button(item?.isCloudOnly == true ? "Download & Open" : "Open") {
                        store.openQuickOpenResult(id)
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(offline)
                } else if case .link = step {
                    Text("You can undo this in the editor.").font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    Spacer()
                    Button("Insert Link") { operation = .insert }
                        .keyboardShortcut(.defaultAction).disabled(offline || preview == nil)
                } else {
                    Text(step == .compose ? "Add text at the end of this note." : "You can undo this in the editor.")
                        .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    Spacer()
                    if step == .compose {
                        Button("Preview Addition") { step = .confirm }
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(preview?.addition(thought) == nil || preview?.writable != true || offline)
                    } else {
                        Button(preview?.selection == nil ? "Open & Add" : "Add to Note") { operation = .append }
                            .keyboardShortcut(.defaultAction).disabled(offline || preview == nil)
                    }
                }
            }.padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor)
        .disabled(operation != nil && operation != .load)
        .interactiveDismissDisabled(!thought.isEmpty || (operation != nil && operation != .load))
        .presentationPreventsAppTermination(thought.isEmpty ? nil : true)
        .onDisappear { store.hasQuickOpenAddition = false }
        .onChange(of: store.quickOpenQuitRequest) {
            // An append already in progress owns the text until it succeeds or fails.
            if !thought.isEmpty, operation != .append, pendingExit == nil { pendingExit = .quit }
        }
        .alert("Discard this addition?", isPresented: Binding(get: { pendingExit != nil }, set: { if !$0 { pendingExit = nil } }), presenting: pendingExit) { exit in
            Button("Keep Writing", role: .cancel) { if step == .compose { composing = true } }
            Button(exit == .quit ? "Discard & Quit" : "Discard", role: .destructive) {
                thought = ""
                store.hasQuickOpenAddition = false
                if exit == .quit {
                    store.quitAfterQuickOpen = true
                    dismiss()
                } else {
                    message = nil
                    step = .inspect
                }
            }
        } message: { _ in Text("The text you wrote here will be lost. The note stays unchanged.") }
        .task(id: operation) { if let operation { await run(operation) } }
    }

    private func noteActions(_ preview: CommandDestination) -> some View {
        HStack(spacing: 20) {
            Button("Copy Link", systemImage: "link") { operation = .copy }
                .keyboardShortcut("c", modifiers: [.shift, .command])
                .help("Copy note link (⇧⌘C)")
            Button("Add to Note…", systemImage: "text.append") { message = nil; step = .compose }
                .keyboardShortcut("a", modifiers: [.shift, .command]).disabled(!preview.writable)
                .help("Add text to this note (⇧⌘A)")
            if let origin, origin.id != id, let link = preview.markdownLink(for: origin) {
                Button("Insert Link…", systemImage: "link.badge.plus") { message = nil; step = .link(link) }
                    .keyboardShortcut("l")
                    .help("Preview a link in \(origin.id.fileName) (⌘L)")
                    .accessibilityLabel("Preview a link in \(origin.id.fileName)")
            }
        }.font(.callout).buttonStyle(.plain)
    }

    private var inspection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let preview, !offline {
                let excerpt = String(preview.text.prefix(2400))
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if excerpt.isEmpty { Text("This note is empty.").foregroundStyle(.secondary) }
                        else if id.format == .markdown { QuickOpenNotePreview(markdown: excerpt) }
                        else { Text(verbatim: excerpt).font(.system(.body, design: .monospaced)) }
                        if excerpt.utf8.count < preview.text.utf8.count { Text("…").foregroundStyle(.secondary) }
                    }.textSelection(.enabled).lineSpacing(3).frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                .background(colors.listBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 9))
                if preview.link != nil {
                    if preview.hasDraft {
                        Text("You’re seeing the saved file. Open the note to check your unsaved changes.").font(.callout)
                    } else if !preview.writable { Text("This note is read-only.").font(.callout) }
                    else if let origin, origin.id != id, preview.markdownLink(for: origin) == nil {
                        Text("To insert a link, select words or place the cursor in a paragraph.").font(.callout)
                    }
                }
            } else {
                Spacer()
                if offline {
                    Label("Reconnect this library to open the file.", systemImage: "externaldrive.badge.exclamationmark")
                    Spacer()
                }
            }
            if let item {
                let row = RecentlyChangedRowItem(item: item, libraryName: store.libraryLabel(for: id.libraryID))
                if store.canCompareChange(row) {
                    Button("Compare with Last Read Version") {
                        dismiss()
                        store.compareChange(row)
                    }.keyboardShortcut("d", modifiers: [.shift, .command])
                }
            }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var addition: some View {
        VStack(alignment: .leading, spacing: 10) {
            if step == .compose {
                Text("What would you like to add?").font(.headline)
                TextEditor(text: Binding(get: { thought }, set: {
                    thought = $0
                    store.hasQuickOpenAddition = !$0.isEmpty
                })).font(.body).focused($composing)
                    .accessibilityLabel("Text to add").scrollContentBackground(.hidden)
                    .padding(8).background(colors.listBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 9))
                    .task {
                        await Task.yield()
                        if !Task.isCancelled { composing = true }
                    }
            } else if let preview {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if !preview.text.isEmpty {
                            Text("End of note").font(.headline)
                            Text(verbatim: String(preview.text.suffix(260))).foregroundStyle(colors.mutedText.swiftUIColor)
                            Divider()
                        }
                        Text("What you’ll add").font(.headline)
                        Text(verbatim: preview.addition(thought) ?? "").textSelection(.enabled)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                if message != nil {
                    Button("Refresh Preview") { step = .compose; operation = .load }.keyboardShortcut("r")
                }
                Spacer()
                Button("Copy Text") {
                    NSPasteboard.general.clearContents()
                    message = NSPasteboard.general.setString(thought, forType: .string) ? "Text copied." : "Couldn’t copy the text. Try again."
                }.disabled(thought.isEmpty)
            }
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private func insertion(_ link: String) -> some View {
        if let origin, let range = Range(origin.range, in: origin.text) {
            let before = origin.text[..<range.lowerBound]
            let after = origin.text[range.upperBound...]
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Insert in \(origin.id.fileName)").font(.headline).lineLimit(2).truncationMode(.middle)
                    Text(verbatim: "\(store.libraryLabel(for: origin.id.libraryID)) › \(origin.id.relativePath)")
                        .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    if !range.isEmpty {
                        Text("Selected text").font(.subheadline.weight(.medium))
                        Text(verbatim: String(origin.text[range]))
                    }
                    Text("With the link").font(.subheadline.weight(.medium))
                    HStack {
                        let prefix = String(before.suffix(110).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? "")
                        let suffix = String(after.prefix(110).prefix { !$0.isNewline })
                        Text("\(Text(verbatim: prefix))\(Text(verbatim: link).bold())\(Text(verbatim: suffix))")
                            .font(.system(.body, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14).background(colors.listBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 9))
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
    }

    private func goBack() {
        switch step {
        case .inspect: back()
        case .compose:
            if thought.isEmpty { message = nil; step = .inspect }
            else { pendingExit = .back }
        case .confirm: step = .compose
        case .link: message = nil; step = .inspect
        }
    }

    private func run(_ action: Operation) async {
        message = nil
        defer { if !Task.isCancelled { operation = nil } }
        do {
            if action == .load {
                preview = nil
                guard !offline else { return }
                if item?.isCloudOnly == true { throw CommandDestination.Failure.cloud }
                preview = try await CommandDestination.preview(id, in: store)
                if step == .compose, let preview, !preview.writable {
                    message = preview.hasDraft ? CommandDestination.Failure.draft.localizedDescription : CommandDestination.Failure.readOnly.localizedDescription
                }
                return
            }
            guard let preview, preview.id == id else { throw CommandDestination.Failure.changed }
            switch action {
            case .load: return
            case .copy:
                try await preview.recheck(in: store)
                guard let link = preview.link else { throw CommandDestination.Failure.unavailable }
                NSPasteboard.general.clearContents()
                message = NSPasteboard.general.setString(link.absoluteString, forType: .string) ? "Note link copied." : "Couldn’t copy the link. Try again."
            case .insert:
                guard let origin, case let .link(markdown) = step, preview.markdownLink(for: origin) == markdown
                else { throw CommandDestination.Failure.editor }
                try await preview.insertLink(at: origin, in: store)
                dismiss()
            case .append:
                try await preview.append(thought, in: store)
                dismiss()
            }
        } catch {
            guard !Task.isCancelled else { return }
            message = error.localizedDescription
        }
        if let message { AccessibilityNotification.Announcement(message).post() }
    }
}
