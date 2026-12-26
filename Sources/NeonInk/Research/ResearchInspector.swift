import NeonInkCore
import NeonInkKit
import SwiftUI

extension FocusedValues {
    @Entry var researchQueryFocused: Bool?
}

struct ResearchReturnCommand: View {
    let submit: (() -> Void)?
    let editing: Bool
    let canReturn: Bool
    let returnToReader: () -> Void

    var body: some View {
        if let submit {
            Button("Search with Exa", action: submit)
                .keyboardShortcut(.return, modifiers: .command)
        } else if editing {
            Button("Return to Reader", action: returnToReader)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canReturn)
        }
    }
}

struct ResearchInspector: View {
    let store: AppStore
    @Bindable var research: PassageResearch
    @Environment(AppSceneCoordinator.self) private var coordinator
    @Environment(\.openSettings) private var openSettings
    @FocusState private var editingQuery: Bool
    @State private var expanded: Int?
    private var colors: ThemePaletteColors { store.activeColors }
    private var canSearch: Bool { store.canSearchExa(for: research.documentID.libraryID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Research").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Research Settings", systemImage: "gearshape") {
                    coordinator.selectedSettingsTab = .research
                    openSettings()
                }.labelStyle(.iconOnly).help("Research Settings")
                Button("Back to Note", systemImage: "xmark") { store.closeResearch() }
                    .help("Back to Note (Esc)").keyboardShortcut(.cancelAction)
            }
            .buttonStyle(.borderless)
            .padding(.top, 14).padding(.horizontal, 16)

            VStack(alignment: .leading, spacing: 10) {
                TextField("Search the web", text: $research.query, axis: .vertical)
                    .lineLimit(1...6).focused($editingQuery)
                    .accessibilityLabel("Search text for Exa")
                    .focusedValue(\.researchQueryFocused, true)
                    .onChange(of: research.query) { expanded = nil }
                if canSearch || research.searching {
                    Text("Only the text above goes to Exa when you search.")
                        .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    if research.searching {
                        HStack {
                            ProgressView().controlSize(.small)
                            Button("Cancel Search") { research.cancel() }
                        }
                    } else {
                        Button("Search with Exa", systemImage: "magnifyingglass", action: submit)
                            .buttonStyle(.borderedProminent)
                            .help("Search with Exa (⌘Return in the search field)")
                            .disabled(research.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || research.pending != nil)
                    }
                } else {
                    Text("Search is paused for this library. Check your key, library access and budget in Research Settings.")
                    Button("Collect a Link…") { store.presentCollect(url: nil) }
                }
                if research.results != nil, research.documentID.format == .markdown {
                    Button("Use Selection", systemImage: "text.cursor") { store.researchSelection() }
                        .disabled(!store.canResearchSelection || research.pending != nil)
                        .help("Select words in your draft, choose Use Selection, then choose Cite. This reuses your search results.")
                }
                if let message = research.message {
                    Text(verbatim: message).textSelection(.enabled)
                }
                if research.pending != nil {
                    ProgressView("Checking the draft…").controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let results = research.results {
                            if results.isEmpty {
                                Text("No sources found. Try a shorter question.").padding(16)
                            }
                            ForEach(results.indices, id: \.self) { index in
                                result(results[index], index: index)
                            }
                        }
                    }
                }
                .onChange(of: research.feedbackID) { _, id in
                    if let id, let result = research.citationResult {
                        scroll.scrollTo(id)
                        AccessibilityNotification.Announcement(result.text).post()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.sidebarBackground.swiftUIColor)
        .tint(colors.accent.swiftUIColor)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.research")
        .onAppear { editingQuery = true }
        .onChange(of: research.results) { _, results in
            expanded = nil
            if let results {
                AccessibilityNotification.Announcement(results.isEmpty ? "No sources found." : "Found \(results.count) sources.").post()
            }
        }
        .onChange(of: research.message) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .onExitCommand { store.closeResearch() }
    }

    private func submit() {
        guard store.passageResearch === research else { return }
        store.submitResearch()
    }

    private func result(_ source: ResearchSource, index: Int) -> some View {
        let host = source.url.host() ?? source.url.absoluteString
        let title = source.title.isEmpty ? host : source.title
        let metadata = source.displayMetadata()
        let excerpts = ResearchExcerpt.visibleText(source.excerpts)
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            if !metadata.isEmpty {
                Text(verbatim: metadata).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
            }
            Text(verbatim: title).font(.headline).accessibilityAddTraits(.isHeader)
            Link(destination: source.url) {
                Label(host, systemImage: "arrow.up.right.square")
            }.help(source.url.absoluteString).foregroundStyle(colors.link.swiftUIColor)
            ForEach(excerpts.indices, id: \.self) { position in
                if position == 0 || expanded == index {
                    Text(verbatim: excerpts[position]).lineSpacing(3)
                        .lineLimit(expanded == index ? nil : 4).textSelection(.enabled)
                }
            }
            if expanded == index {
                Text(verbatim: source.url.absoluteString).font(.caption).textSelection(.enabled)
            }
            HStack(spacing: 14) {
                Button(expanded == index ? "Less" : "Read", systemImage: "book") {
                    expanded = expanded == index ? nil : index
                }.accessibilityHint("Show or hide excerpts from \(title)")
                if research.documentID.format == .markdown {
                    Button("Cite", systemImage: "quote.closing") { store.cite(source, at: index) }
                        .disabled(research.pending != nil)
                        .help("Add a Markdown link to your draft")
                        .accessibilityHint("Add a link to \(title) in your draft")
                }
                Button("Copy Citation", systemImage: research.resultIndex == index && research.citationResult == .copied ? "checkmark" : "doc.on.doc") {
                    research.copyCitation(source, at: index)
                }.labelStyle(.iconOnly).help("Copy Citation")
                    .disabled(research.pending != nil)
                Button("Collect", systemImage: "bookmark") { store.presentCollect(source: source, libraryID: research.documentID.libraryID) }
                    .accessibilityHint("Open \(title) in Collect")
            }
            .buttonStyle(.link)
            .padding(.vertical, 4)
            if research.resultIndex == index, let result = research.citationResult, let id = research.feedbackID {
                VStack(alignment: .leading, spacing: 8) {
                    if result == .copied {
                        Label(result.text, systemImage: "checkmark").font(.callout)
                    } else {
                        Text(verbatim: result.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    switch result {
                    case .failed, .copyFailed:
                        Button("Copy Citation") { research.copyCitation(source, at: index) }
                    default: EmptyView()
                    }
                }
                .id(id)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 8)
        .accessibilityElement(children: .contain)
    }
}
