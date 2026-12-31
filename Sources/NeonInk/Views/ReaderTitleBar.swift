import NeonInkCore
import SwiftUI

struct ReaderTitleBar: ToolbarContent {
    static let collectSymbol = "bookmark"
    @Bindable var store: AppStore
    let capabilities: ReaderWorkspaceCapabilities
    let summary: ReaderWorkspaceReviewSummary
    let previewStatus: String?
    @State private var showsPreviewDetails = false
    @State private var titleHovered = false
    @State private var showDocumentMenu = false
    @FocusState private var titleFocused: Bool

    var body: some ToolbarContent {
        if !store.isDistractionFree && (store.currentDocumentID != nil || store.canGoBack || store.canGoForward) {
            ToolbarItemGroup(placement: .navigation) {
                Button("Back", systemImage: "chevron.left") { store.goBack() }
                    .disabled(!store.canGoBack).help("Back (⌘[)")
                Button("Forward", systemImage: "chevron.right") { store.goForward() }
                    .disabled(!store.canGoForward).help("Forward (⌘])")
            }
        }
        if let draft = store.noteDrafts.active {
            ToolbarItem(placement: .principal) {
                NoteDraftTitle(store: store, draft: draft).id(draft.id)
            }.sharedBackgroundVisibility(.hidden)
        } else if let id = store.currentDocumentID {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    titleMenu(id)
                    if store.activeFavoriteTarget == id {
                        let favorite = store.isFavorite(id)
                        let action = favorite ? "Remove from Favorites" : "Add to Favorites"
                        Button {
                            store.toggleFavorite(id)
                        } label: {
                            Image(systemName: favorite ? "star.fill" : "star")
                                .foregroundStyle(favorite ? store.activeColors.accent.swiftUIColor : Color.secondary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help(action + " (⌘D)")
                        .accessibilityLabel(action)
                        .accessibilityAddTraits(favorite ? .isSelected : [])
                        .accessibilityIdentifier("reader.toolbar.favorite")
                    }
                }
                .frame(minWidth: 120, idealWidth: 245, maxWidth: 340)
                .accessibilityElement(children: .contain)
            }
            .sharedBackgroundVisibility(.hidden)
            .visibilityPriority(.high)
            if store.isDistractionFree {
                ToolbarItem(placement: .primaryAction) {
                    Button("Exit Focus", systemImage: "arrow.down.right.and.arrow.up.left") {
                        store.isDistractionFree = false
                    }
                    .labelStyle(.titleAndIcon).help("Exit Focus (⇧⌘F)")
                }
            } else {
                ToolbarItem(placement: .automatic) {
                    Button("Collect", systemImage: Self.collectSymbol) { store.presentCollect() }
                        .disabled(!store.canCollect).help("Collect a web page (⌥⌘L)")
                }
                .visibilityPriority(.low)
                if let previewStatus {
                    ToolbarItem(placement: .automatic) {
                        Button(previewStatus, systemImage: "lock.shield") { showsPreviewDetails = true }
                            .labelStyle(.titleAndIcon)
                            .help("Isolated HTML preview · \(previewStatus)")
                            .popover(isPresented: $showsPreviewDetails) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Label("Isolated HTML · \(previewStatus)", systemImage: "lock.shield").font(.headline)
                                    Text("This read-only preview blocks network access. The JavaScript setting applies to every HTML file, including revisions.")
                                        .fixedSize(horizontal: false, vertical: true)
                                    Button("\(NeonInkSettingsTab.privacy.title)…") {
                                        showsPreviewDetails = false
                                        store.requestsPrivacySettings = true
                                    }
                                }.padding(16).frame(width: 290)
                            }
                    }
                }
                ToolbarItem(placement: .automatic) {
                    Button(store.findActionTitle, systemImage: "magnifyingglass") {
                        if capabilities.shouldDisplayEditorPane { store.sourceEditor.find(.showFindPanel) }
                        else if store.find.isPresented { store.find.close() }
                        else { store.openFind() }
                    }
                    .disabled(!capabilities.canFindInDocument)
                    .help(store.findActionTitle + " (⌘F)")
                }
                if !capabilities.isHTMLDocument {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                    ToolbarItem(placement: .primaryAction) {
                        DocumentModeMenu(
                            mode: store.openingMode ?? store.sourceEditor.mode,
                            canUseLive: !capabilities.hasEditorConflict,
                            select: { store.sourceEditor.selectMode($0) }
                        )
                        .disabled(store.openingMode != nil || (capabilities.shouldDisplayEditorPane ? !capabilities.canReturnToReader : !capabilities.canStartEditing))
                        .help(ReaderWorkspaceCopy.documentModeHelp(capabilities: capabilities))
                    }
                    .visibilityPriority(.high)
                    if capabilities.shouldDisplayEditorPane {
                        ToolbarItem(placement: .primaryAction) {
                            DictationMenu(writeFirst: store.writeByVoiceFirst, voice: store.sourceEditor.dictation) {
                                guard store.canPresentWorkspaceSheet, store.itemReaderWindow?.attachedSheet == nil else { return }
                                store.savedCommandRequest = .askByVoice
                                store.isQuickOpenPresented = true
                            }
                        }
                    }
                }
                ToolbarSpacer(.fixed, placement: .primaryAction)
                ToolbarItem(placement: .primaryAction) {
                    let isActive = capabilities.isReviewInspectorVisible
                    Toggle("Review", systemImage: summary.hasAttentionNeeded ? "exclamationmark.bubble" : "text.bubble", isOn: Binding(
                        get: { isActive },
                        set: { show in
                            if show { store.selectInspector(.review, pin: true) } else { store.hideInspector() }
                        }
                    ))
                    .toggleStyle(.button)
                    .labelStyle(.iconOnly)
                    .badge(summary.pendingCount)
                    .help(ReaderWorkspaceCopy.reviewButtonHelp(isActive: isActive, summary: summary))
                    .accessibilityLabel(ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: summary))
                    .accessibilityIdentifier("reader.toolbar.reviewButton")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(store.inspectorVisible ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.right") {
                        NeonInkCommands.performToggleInspectorCommand(on: store)
                    }
                    .help(store.inspectorVisible ? "Hide Inspector (⌥⌘O)" : "Show Inspector (⌥⌘O)")
                }
                .visibilityPriority(.high)
            }
        }
    }

    private func titleMenu(_ id: DocumentID) -> some View {
        let location = store.displayLocation(id)
        let path = "\(store.libraryLabel(for: id.libraryID)) › \(id.relativePath)"
        return Button { showDocumentMenu.toggle() } label: {
            HStack(spacing: 8) {
                if id.format == .html { HTMLFileIcon() }
                VStack(alignment: .leading, spacing: 1) {
                    Text(id.fileName).font(.headline).truncationMode(.middle)
                    if !store.isDistractionFree || titleHovered || titleFocused {
                        Text(location).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                    }
                }
                Image(systemName: "chevron.down").font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showDocumentMenu, arrowEdge: .bottom) {
            DocumentMenu(store: store, id: id)
        }
        .onHover { titleHovered = $0 }.focused($titleFocused)
        .onChange(of: store.currentDocumentID) { _, _ in showDocumentMenu = false }
        .help(path).accessibilityLabel("\(id.fileName), \(location), document actions and headings")
        .accessibilityIdentifier("reader.toolbar.title")
    }
}

/// The current mode on the closed control, and plain names with a checkmark in the menu.
struct DocumentModeMenu: View {
    let mode: MarkdownWorkspaceMode
    let canUseLive: Bool
    let select: (MarkdownWorkspaceMode) -> Void

    static func name(_ mode: MarkdownWorkspaceMode) -> String {
        switch mode {
        case .read: "Read"
        case .live: "Live"
        case .source: "Source"
        }
    }

    var body: some View {
        Menu(Self.name(mode)) {
            ForEach([MarkdownWorkspaceMode.read, .live, .source], id: \.self) { option in
                Toggle(Self.name(option), isOn: Binding(get: { option == mode }, set: { _ in select(option) }))
                    .disabled(option == .live && !canUseLive)
            }
        }
        .fixedSize()
        .accessibilityLabel("Document mode")
        .accessibilityValue(Self.name(mode))
        .accessibilityIdentifier("reader.toolbar.modeMenu")
    }
}

struct DocumentMenu: View {
    let store: AppStore
    let id: DocumentID
    @State private var filter = ""
    @Environment(\.dismiss) private var dismiss

    private var headings: [OutlineHeading] {
        guard !store.showSourceView || store.sourceEditor.isEditing,
              let document = store.loadedDocument, document.id == id else { return [] }
        return document.outline
    }

    var body: some View {
        let matches = filter.isEmpty ? headings : headings.filter { $0.title.localizedCaseInsensitiveContains(filter) }
        VStack(alignment: .leading, spacing: 10) {
            Text(store.libraryLabel(for: id.libraryID)).font(.headline)
            Text(id.relativePath).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Show in Finder", systemImage: "folder") { dismiss(); store.revealInFinder(id) }
                if id.format == .markdown {
                    Button("Copy Link", systemImage: "link") { dismiss(); store.copyNoteLink(id) }
                        .disabled(store.loadedDocument?.id != id)
                    if store.canTag(id) {
                        Button("Add Tag…", systemImage: "tag") { dismiss(); store.presentTagPicker(for: id) }
                    }
                }
            }.controlSize(.small)
            if !headings.isEmpty {
                Divider()
                TextField("Jump to heading", text: $filter)
                    .onSubmit { if let first = matches.first { jump(first) } }
                if matches.isEmpty { Text("No matching headings").foregroundStyle(.secondary) }
                else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(matches) { heading in
                                HStack(spacing: 4) {
                                    Button { jump(heading) } label: {
                                        Text(heading.title)
                                            .fontWeight(heading.id == store.activeHeadingID ? .bold : .regular)
                                            .lineLimit(2).multilineTextAlignment(.leading)
                                            .padding(.leading, CGFloat(max(0, min(5, heading.level - 1))) * 10)
                                            .padding(.vertical, 4)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    Button("Copy Heading Link", systemImage: "link") {
                                        dismiss()
                                        store.copyNoteLink(id, heading: heading)
                                    }
                                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                                    .frame(width: 24, height: 24)
                                    .help("Copy link to “\(heading.title)”")
                                    .accessibilityLabel("Copy link to \(heading.title)")
                                }
                            }
                        }
                    }.frame(maxHeight: min(280, CGFloat(matches.count) * 32))
                }
            }
            Divider()
            HStack {
                Button("Outline") { dismiss(); store.selectInspector(.outline, pin: true) }
                Button("Backlinks") { dismiss(); store.selectInspector(.backlinks, pin: true) }
                Button("Review") { dismiss(); store.selectInspector(.review, pin: true) }
            }
            if !store.sourceEditor.isEditing {
                Button(store.showSourceView ? "Show Formatted Document" : "Show Source") { dismiss(); store.toggleSourceView() }
                    .disabled(!store.canToggleSourceView)
                if !store.showSourceView, id.format == .markdown {
                    Picker("Reading width", selection: Binding(
                        get: { store.appearance.typography.measure },
                        set: { mode in store.themes.updateTypography { $0.measure = mode } }
                    )) {
                        Text("Comfortable").tag(ReadingMeasure.comfortable)
                        Text("Custom").tag(ReadingMeasure.custom)
                    }.pickerStyle(.segmented)
                }
                ComparisonDestinations(store: store) { dismiss() }
            }
            Button(store.isDistractionFree ? "Exit Focus" : "Enter Focus") { dismiss(); store.isDistractionFree.toggle() }
        }.padding(16).frame(width: 350, alignment: .leading)
    }

    private func jump(_ heading: OutlineHeading) {
        guard store.currentDocumentID == id else { return }
        dismiss()
        store.jumpToHeading(heading)
    }
}

struct KeyboardHelp: View {
    let store: AppStore
    @Environment(\.dismiss) private var dismiss

    private func section(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(rows, id: \.0) { row in
                HStack {
                    Text(row.0)
                    Spacer()
                    Text(row.1).monospaced().foregroundStyle(.secondary)
                }.accessibilityElement(children: .combine)
            }
        }
    }

    var body: some View {
        let voice = store.sourceEditor.dictation
        let writeFirst = store.writeByVoiceFirst
        VStack(alignment: .leading, spacing: 14) {
            Text("Keyboard Shortcuts").font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    section("Voice in Live and Source", writeFirst
                        ? [("Write by Voice", voice.shortcut.label), ("Dictate on This Mac", VoiceShortcut.local.label)]
                        : [("Dictate on This Mac", voice.shortcut.label)])
                    if !writeFirst {
                        Text(store.readingSample ? "Field Notes uses local dictation." : "Turn on Write by Voice in Settings → Writing to use your dictation shortcut for voice edits.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    section("Library", [
                        ("New Note", "⌘N"), ("New Folder", "⇧⌘N"), ("Collect", "⌥⌘L"),
                        ("Quick Open", "⌘K"), ("Search Text", "⌥⌘F"), ("Inbox", "⇧⌘I"),
                        ("Run Saved Command", "⌃⌘1 to ⌃⌘9")
                    ])
                    section("Document", [
                        ("Find in Document", "⌘F"), ("Live Preview or Read", "⌥⌘E"), ("Toggle Source", "⌥⌘U"),
                        ("Fold or Unfold Section", "⌥⌘K"), ("Show or Hide Inspector", "⌥⌘O"),
                        ("Show Backlinks", "⌥⌘B"), ("Show Review", "⌥⌘R"), ("Enter or Exit Focus", "⇧⌘F")
                    ])
                    section("Live and Source", [
                        ("Bold", "⌘B"), ("Italic", "⌘I"), ("Inline Code", "⌘E"), ("Insert Link", "⇧⌘K"),
                        ("Toggle Task in Live", "⌥⌘↩"), ("Return to Reader", "⌘↩")
                    ])
                }.padding(.trailing, 12)
            }.frame(height: 470)
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(24).frame(width: 380)
    }
}
