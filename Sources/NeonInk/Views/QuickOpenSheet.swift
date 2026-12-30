import Accessibility
import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct QuickOpenSheet: View {
    let store: AppStore
    let width: CGFloat
    let settings: (NeonInkSettingsTab?) -> Void
    let focusSearch: () -> Void
    @State private var search = QuickOpenStore()
    @State private var preview = QuickOpenPreview()
    @FocusState private var focus: Focus?
    @State private var origin: CommandSelection?
    @State private var pendingRecipe: SavedCommand?
    @State private var commandDraft: SavedCommand?
    @State private var notice: String?
    private enum Focus { case search, preview }

    private var colors: ThemePaletteColors { store.activeColors }
    private var library: UUID? { store.quickOpenCatalog.libraryID }
    private var list: QuickOpenList { search.list(in: store) }

    var body: some View {
        VStack(spacing: 0) {
            switch search.route {
            case let .agent(question):
                AgentPanel(store: store, question: question) { store.beginAsk(""); search.route = .ask("") }
            case .askByVoice:
                AskVoiceStart(store: store, back: back) { transcript in
                    freshQuestion(transcript, command: nil)
                }
            case .ask:
                if let session = store.askSession {
                    QuickOpenAskPanel(session: session, inspector: false, back: back, dismiss: dismiss,
                                      openWritingSettings: writingSettings, openAgent: {
                                          session.cancel()
                                          search.route = .agent(session.answer == nil && session.recipe == nil ? session.question : "")
                                      })
                                      .id(ObjectIdentifier(session))
                } else {
                    Color.clear.frame(height: 1).onAppear { back() }
                }
            case let .compose(action):
                composer(action)
            case .savedCommands:
                SavedCommandsView(store: store.savedCommands, app: store, colors: colors,
                                  previewInput: store.savedCommandPreview, cancel: back, run: { start($0) })
                    .frame(height: 510)
            case let .savedCommand(command):
                composer(command.composition, command: command)
            case let .preview(adjustment):
                QuickOpenPreviewPane(store: store.themes, adjustment: adjustment, change: change, cancel: back) {
                    preview.apply(adjustment, in: store.themes)
                    dismiss()
                }
                .focused($focus, equals: .preview)
                .onAppear { focus = .preview }
            case let .actions(id):
                QuickOpenDocumentPanel(store: store, id: id, origin: origin, back: back, dismiss: dismiss).id(id)
                    .frame(height: 454)
            case .search:
                browser(list)
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 10)
            }
        }
        .frame(width: width > 0 ? min(640, max(360, width - 40)) : 600)
        .foregroundStyle(colors.text.swiftUIColor)
        .tint(colors.accent.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor)
        .onAppear {
            origin = CommandSelection(store)
            openRequest()
        }
        .alert("Start a new question?", isPresented: Binding(get: { pendingRecipe != nil }, set: { if !$0 { pendingRecipe = nil } }),
               presenting: pendingRecipe) { command in
            Button("Cancel", role: .cancel) {}
            Button("Start Question", role: .destructive) { freshQuestion("", command: command) }
        } message: { _ in Text("Starting this command clears earlier answers. You can return to an unfinished question in Ask.") }
        .onDisappear { preview.cancel(in: store.themes) }
    }

    /// Keep the result mounted while its command is being named. It owns the
    /// transcript, edits and quit protection. Disabling it also gives Escape
    /// and Return to the editor.
    private func composer(_ action: QuickOpenComposition, command: SavedCommand? = nil) -> some View {
        ZStack(alignment: .top) {
            if let commandDraft {
                // Give the editor first claim on Return and Escape. Saving a
                // recipe must never start another run or apply this result.
                SavedCommandEditor(store: store.savedCommands, app: store, colors: colors, initial: commandDraft,
                                   previewInput: store.savedCommandPreview, close: { self.commandDraft = nil }, run: nil)
                    .frame(height: 510)
                    .background(colors.windowBackground.swiftUIColor)
                    .zIndex(1)
            }
            QuickOpenComposePanel(store: store, action: action, back: back, dismiss: dismiss, openWritingSettings: writingSettings,
                                  command: command, saveAs: { notice = nil; commandDraft = $0 }, editingCommand: commandDraft != nil)
                .opacity(commandDraft == nil ? 1 : 0)
                .accessibilityHidden(commandDraft != nil)
                .allowsHitTesting(commandDraft == nil)
        }
    }

    private func openRequest() {
        guard let request = store.takeSavedCommandRequest() else { return }
        focus = nil
        switch request {
        case .askByVoice: search.show(.askByVoice, returning: false)
        case .manage: search.show(.savedCommands, returning: false)
        case let .run(id):
            if let command = store.savedCommands.commands.first(where: { $0.id == id }) {
                start(command, returning: false)
            } else {
                search.show(.savedCommands, returning: false)
                announce("This command is no longer available.")
            }
        }
    }

    private func start(_ command: SavedCommand, returning: Bool = true) {
        notice = nil
        focus = nil
        if let hint = store.savedCommandHint(for: command, hasSelection: QuickOpenStore.hasSelection(in: store)) {
            if !returning { search.show(.savedCommands, returning: false) }
            announce(hint)
        } else if command.input == .question {
            if store.askSession?.hasAnswers == true { pendingRecipe = command }
            else { freshQuestion("", command: command) }
        } else if command.input == .reading {
            store.readingAfterQuickOpen = command
            dismiss()
        } else {
            search.show(.savedCommand(command), returning: returning)
        }
    }

    private func announce(_ message: String) {
        notice = message
        AccessibilityNotification.Announcement(message).post()
    }

    private func browser(_ results: QuickOpenList) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Quick Open", text: $search.query, prompt: Text("Find a note, action or setting"))
                    .textFieldStyle(.plain).font(.title3)
                    .focused($focus, equals: .search)
                    .onSubmit { submit() }
                    .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat], action: moveSelection)
                    .onKeyPress(keys: [.rightArrow]) { key in
                        guard key.modifiers.intersection([.command, .shift, .option, .control]).isEmpty,
                              let editor = NSApp.keyWindow?.firstResponder as? NSTextView, !editor.hasMarkedText(),
                              Self.canShowActions(query: search.query, text: editor.string, selection: editor.selectedRange()),
                              case let .open(id) = search.selection else { return .ignored }
                        showActions(id)
                        return .handled
                    }
                    .accessibilityHint("Type > for actions, # for headings or ? for a question. Press Right Arrow at the end of your search to preview a file.")
                if QuickOpenQuery(search.query).mode == .files, let library { scopeMenu(library) }
                Button("Close", systemImage: "xmark.circle.fill", action: back)
                    .keyboardShortcut(.cancelAction).labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Close Quick Open")
            }.padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if let message = results.message {
                            Text(message).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor).padding(10)
                            if results.canExpand {
                                Button("Search all libraries for “\(search.query)”") { search.scope = .all }
                                    .lineLimit(2).padding(.horizontal, 10)
                            }
                        }
                        ForEach(results.sections, id: \.title) { section in
                            Text(section.title).font(.callout.weight(.medium)).foregroundStyle(colors.mutedText.swiftUIColor)
                                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(section.files) { row in
                                fileRow(row).id(QuickOpenAction.open(row.id))
                            }
                            ForEach(section.commands) { command in
                                commandRow(command).id(command.id)
                            }
                        }
                    }.padding(.horizontal, 10).padding(.bottom, 10)
                }
                .onChange(of: search.selection, initial: true) { _, target in
                    if let target { proxy.scrollTo(target) }
                }
            }
            Divider()
            footer(results)
        }
        .frame(height: store.libraries.isEmpty ? 310 : 454)
        .onChange(of: results.first, initial: true) { search.reconcile(results) }
        .onChange(of: search.selection.map(results.contains)) { _, present in
            if present == false { search.reconcile(results) }
        }
        .task {
            // Wait until the newly mounted field can receive focus. In particular,
            // the inspector's Escape event still owns the previous responder.
            await Task.yield()
            if !Task.isCancelled, search.route == .search { focus = .search }
        }
        .onChange(of: search.query) { search.reconcile(list, reset: true) }
        .onChange(of: search.scope) { search.reconcile(list, reset: true); focus = .search }
    }

    static func canMoveSelection(modifiers: EventModifiers, hasMarkedText: Bool) -> Bool {
        !hasMarkedText && modifiers.isDisjoint(with: [.command, .shift, .option, .control])
    }

    private func moveSelection(_ key: KeyPress) -> KeyPress.Result {
        let editor = NSApp.keyWindow?.firstResponder as? NSTextView
        guard Self.canMoveSelection(modifiers: key.modifiers, hasMarkedText: editor?.hasMarkedText() == true) else { return .ignored }
        let live = list
        guard let next = search.move(by: key.key == .upArrow ? -1 : 1, in: live) else { return .ignored }
        if let command = live.sections.lazy.flatMap(\.commands).first(where: { $0.id == next }) {
            AccessibilityNotification.Announcement([command.title, command.detail, command.spokenShortcut].filter { !$0.isEmpty }.joined(separator: ", ")).post()
        } else if case let .open(id) = next {
            let cloud = search.matches(in: store.quickOpenCatalog).rows.first { $0.id == id }?.item.isCloudOnly == true
            AccessibilityNotification.Announcement("\(id.fileName), \(store.displayLocation(id))" + (cloud ? ", in iCloud" : "")).post()
        }
        return .handled
    }

    private func scopeMenu(_ library: UUID) -> some View {
        let name = store.libraryLabel(for: library)
        let label = search.scope == .all ? "All Libraries" : name
        return Menu {
            Button(name) { search.scope = .local }
            Button("All Libraries") { search.scope = .all }
        } label: {
            Label(label, systemImage: search.scope.symbol(isCloud: store.latestSnapshotsByLibrary[library]?.isICloudDrive == true))
                .lineLimit(1).truncationMode(.middle)
        }.frame(maxWidth: 196).accessibilityLabel("Search in").accessibilityValue(label)
    }

    private func footer(_ results: QuickOpenList) -> some View {
        HStack(spacing: 14) {
            Button("> Actions") { search.query = ">"; focus = .search }
            if QuickOpenStore.canShowHeadings(in: store) {
                Button("# Headings") { search.query = "#"; focus = .search }
            }
            Button(store.askSession == nil ? "? Ask" : "Resume Ask") { ask("") }

            Spacer(minLength: 0)
            if case let .open(id) = search.selection, results.contains(.open(id)) {
                Button { store.revealInFinder(id) } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("Show in Finder  ⌘↩").fixedSize()
                        Text("⌘↩").fixedSize()
                    }
                }.keyboardShortcut(.return, modifiers: .command).accessibilityLabel("Show in Finder").help("Show in Finder (⌘↩)")
                Button("Preview  →") { showActions(id) }.fixedSize()
            }
        }.font(.callout).buttonStyle(.plain).foregroundStyle(colors.mutedText.swiftUIColor)
            .padding(.horizontal, 18).frame(height: 42).background(colors.listBackground.swiftUIColor)
    }

    private func fileRow(_ row: QuickOpenResult) -> some View {
        let selected = search.selection == .open(row.id)
        let location = store.displayLocation(row.id)
        let fullPath = store.quickOpenCatalog.documentLocations.breadcrumbs(row.id, library: store.libraryLabel(for: row.id.libraryID)).first ?? location
        return HStack(spacing: 4) {
            Button { perform(.open(row.id)) } label: {
                HStack(spacing: 10) {
                    if row.id.format == .html { HTMLFileIcon() }
                    else { Image(systemName: "doc.text").foregroundStyle(.secondary) }
                    VStack(alignment: .leading, spacing: 3) {
                        MatchedName(name: row.id.fileName, query: search.query).lineLimit(1).truncationMode(.middle)
                        Group {
                            if let path = QuickOpenPath.evidence(for: row, query: search.query, library: store.libraryLabel(for: row.id.libraryID)) {
                                Text(path).lineLimit(3).multilineTextAlignment(.leading)
                            } else {
                                ViewThatFits(in: .horizontal) {
                                    MatchedName(name: fullPath, query: search.query).fixedSize()
                                    MatchedName(name: location, query: search.query).lineLimit(1).truncationMode(.middle)
                                }
                            }
                        }.font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                    Spacer()
                    if row.item.isCloudOnly { Image(systemName: "icloud.and.arrow.down") }
                    if selected { Image(systemName: "return").foregroundStyle(.secondary) }
                }.contentShape(Rectangle())
            }.accessibilityLabel("\(row.id.fileName), \(location), \(row.id.relativePath)" + (row.item.isCloudOnly ? ", in iCloud" : ""))
                .accessibilityHint(row.item.isCloudOnly ? "Download and open" : "Open document in the reader")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(row.id.relativePath + (row.item.isCloudOnly ? " · Download from iCloud to open" : ""))
            Button { showActions(row.id) } label: {
                Image(systemName: "chevron.right").frame(width: 28, height: 28).contentShape(Rectangle())
            }.accessibilityLabel("Preview \(row.id.fileName) and see actions").help("Preview and actions (→)")
        }.buttonStyle(.plain).padding(.leading, 12).padding(.trailing, 6).padding(.vertical, 8)
            .background(selected ? colors.selection.swiftUIColor : .clear, in: .rect(cornerRadius: 8))
    }

    /// Route advertised shortcuts through the same validation and dismissal as a click.
    /// Only the search results own these keys. Child panels have their own shortcuts.
    private func shortcut(for action: QuickOpenAction) -> KeyboardShortcut? {
        switch action {
        case .newNote: KeyboardShortcut("n")
        case .chooseFolder: KeyboardShortcut("o", modifiers: [.command, .shift])
        case .searchText(""): KeyboardShortcut("f", modifiers: [.command, .option])
        case let .savedCommand(id):
            store.savedCommands.commands.first { $0.id == id }?.shortcut.map { KeyboardShortcut($0.key, modifiers: $0.modifiers) }
        default: nil
        }
    }

    private func commandRow(_ command: QuickOpenCommand) -> some View {
        let selected = search.selection == command.id
        return Button { perform(command.id) } label: {
            HStack(spacing: 10) {
                Image(systemName: command.symbol).frame(width: 18).foregroundStyle(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(command.title).lineLimit(1).truncationMode(.middle)
                    if !command.detail.isEmpty { Text(command.detail).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor).lineLimit(2) }
                }
                Spacer()
                if !command.shortcut.isEmpty {
                    Text(command.shortcut).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityLabel(command.spokenShortcut.isEmpty ? command.shortcut : command.spokenShortcut)
                }
                if selected { Image(systemName: "return").foregroundStyle(.secondary).accessibilityHidden(true) }
            }.padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
                .background(selected ? colors.selection.swiftUIColor : .clear, in: .rect(cornerRadius: 8))
        }.keyboardShortcut(shortcut(for: command.id)).buttonStyle(.plain).disabled(!command.available).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func showActions(_ id: DocumentID) {
        guard list.contains(.open(id)) else { return }
        search.route = .actions(id)
        focus = nil
    }

    private func freshQuestion(_ text: String, command: SavedCommand?) {
        let session = store.askSession ?? AskSession(store: store, question: "")
        store.askSession = session
        session.startSeparate(text, command: command)
        search.route = .ask(text)
    }

    private func ask(_ question: String) {
        store.beginAsk(question)
        search.route = .ask(question)
    }

    private func back() {
        guard !Self.repeatingKey, commandDraft == nil else { return }
        notice = nil
        switch search.route {
        case .savedCommands, .savedCommand:
            focus = nil
            if !search.goBack() { dismiss() }
            return
        case .search: dismiss(); return
        case let .actions(id): search.select(.open(id))
        case .preview: preview.cancel(in: store.themes)
        case .ask, .agent, .askByVoice, .compose: break
        }
        focus = nil
        search.route = .search
    }

    private func change(_ adjustment: QuickOpenAdjustment) {
        search.route = .preview(adjustment)
        preview.show(adjustment, in: store.themes)
    }

    private func writingSettings() {
        settings(.suggestions)
        dismiss()
    }

    private func dismiss() { store.isQuickOpenPresented = false }

    static var repeatingKey: Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
        return event.isARepeat
    }

    private func submit() {
        guard !Self.repeatingKey else { return }
        search.submit(in: list, perform: run)
    }

    private func perform(_ action: QuickOpenAction) {
        guard list.contains(action) else { return }
        run(action)
    }

    private func run(_ action: QuickOpenAction) {
        guard store.isQuickOpenPresented, search.route == .search, !Self.repeatingKey else { return }
        notice = nil
        switch action {
        case let .ask(question): ask(question)
        case let .compose(action):
            guard list.sections.flatMap(\.commands).contains(where: { $0.id == .compose(action) && $0.available }) else {
                AccessibilityNotification.Announcement("Select text in a note first.").post()
                return
            }
            search.route = .compose(action)
        case .savedCommands:
            focus = nil
            search.show(.savedCommands)
        case let .savedCommand(id):
            guard let row = list.sections.lazy.flatMap(\.commands).first(where: { $0.id == .savedCommand(id) }),
                  let command = store.savedCommands.commands.first(where: { $0.id == id }) else { return }
            guard row.available else {
                AccessibilityNotification.Announcement(row.detail).post()
                return
            }
            start(command)
        case let .open(id): store.openQuickOpenResult(id)
        case let .heading(_, heading): dismiss(); store.jumpToHeading(heading)
        case .headings: search.query = "#"; focus = .search
        case .newNote: dismiss(); store.beginCreation(.note)
        case .chooseFolder: store.chooseFolderAfterQuickOpen = true; dismiss()
        case let .searchText(query):
            dismiss()
            store.isDistractionFree = false
            if query.isEmpty {
                store.startTextSearch(filterFocused: false)
            } else {
                store.replaceSearchQuery(query, scope: search.scope == .local ? library.map(FullTextSearchScope.library) : .allLibraries)
            }
            focusSearch()
        case let .settings(tab): settings(tab); dismiss()
        case let .preview(adjustment): change(adjustment)
        }
    }

    static func canShowActions(query: String, text: String, selection: NSRange) -> Bool {
        query == text && selection.length == 0 && selection.location == text.utf16.count
    }

    static func localMatchesHeader(for location: String) -> String { "More matches in \(location)" }
}
