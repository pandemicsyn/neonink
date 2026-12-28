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
    static func resultAnnouncement(_ count: Int) -> String {
        switch count {
        case 0: "No sources found."
        case 1: "Found 1 source."
        default: "Found \(count) sources."
        }
    }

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
                        .help("Select words in your note, choose Use Selection, then choose Cite. This reuses your search results.")
                }
                if let message = research.message {
                    Text(verbatim: message).textSelection(.enabled)
                }
                if research.pending != nil {
                    ProgressView("Checking the note…").controlSize(.small)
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
                AccessibilityNotification.Announcement(Self.resultAnnouncement(results.count)).post()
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
            ResearchResultActions(
                colors: colors, title: title, expanded: expanded == index,
                checkingDraft: research.pending != nil,
                copied: research.resultIndex == index && research.citationResult == .copied,
                read: { expanded = expanded == index ? nil : index },
                cite: research.documentID.format == .markdown ? { store.cite(source, at: index) } : nil,
                copy: { research.copyCitation(source, at: index) },
                collect: { store.presentCollect(source: source, libraryID: research.documentID.libraryID) }
            )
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
                            .disabled(research.pending != nil)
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

struct ResearchResultActions: View {
    let colors: ThemePaletteColors
    let title: String
    let expanded: Bool
    let checkingDraft: Bool
    let copied: Bool
    let read: () -> Void
    let cite: (() -> Void)?
    let copy: () -> Void
    let collect: () -> Void

    @ViewBuilder private var readingActions: some View {
        Button(expanded ? "Less" : "Read", systemImage: "book", action: read)
            .accessibilityHint("Show or hide excerpts from \(title)")
        if let cite {
            Button("Cite", systemImage: "quote.closing", action: cite)
                .disabled(checkingDraft)
                .help("Add a Markdown link to your note. Changes save automatically.")
                .accessibilityHint("Add a link to \(title) in your note. Changes save automatically.")
        }
    }

    @ViewBuilder private var sourceActions: some View {
        Button("Copy", systemImage: copied ? "checkmark" : "doc.on.doc", action: copy)
            .disabled(checkingDraft)
            .help("Copy Citation")
            .accessibilityLabel("Copy Citation")
            .accessibilityHint("Copy a Markdown link to \(title)")
        Button("Collect", systemImage: "bookmark", action: collect)
            .accessibilityHint("Open \(title) in Collect")
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                readingActions
                sourceActions
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) { readingActions }
                HStack(spacing: 6) { sourceActions }
            }
        }
        .buttonStyle(ResultButtonStyle(colors: colors))
        .labelStyle(.titleAndIcon)
        .font(.callout)
    }
}

private struct ResultButtonStyle: ButtonStyle {
    let colors: ThemePaletteColors

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, colors: colors)
    }

    private struct Face: View {
        let configuration: ButtonStyle.Configuration
        let colors: ThemePaletteColors
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            let active = enabled && (hovering || configuration.isPressed)
            let accent = colors.accent.swiftUIColor
            let border = colors.text.swiftUIColor.opacity(contrast == .increased ? 0.65 : 0.22)
            configuration.label
                .padding(.horizontal, 9)
                .frame(minHeight: 26)
                .background(colors.text.swiftUIColor.opacity(0.06), in: shape)
                .background(accent.opacity(active ? (configuration.isPressed ? 0.32 : 0.15) : 0), in: shape)
                .overlay(shape.strokeBorder(active ? accent : border))
                .contentShape(shape)
                .contentShape(.focusEffect, shape)
                .opacity(enabled ? 1 : 0.45)
                .onHover { hovering = $0 }
        }
    }
}
