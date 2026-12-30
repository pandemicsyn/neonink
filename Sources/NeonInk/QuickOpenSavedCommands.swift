import AppKit
import NeonInkCore
import SwiftUI

/// What a menu item asked Quick Open to show. The sheet takes it once.
enum SavedCommandRequest: Equatable {
    case manage
    case run(UUID)
}

extension SavedCommand {
    var composition: QuickOpenComposition {
        if input == .dictation { return .memo }
        return format == .checklist ? .checklist : .rewrite
    }
}

extension SavedCommandShortcut {
    var spokenLabel: String { "Control Command " + rawValue }
}

@MainActor extension AppStore {
    var canUseWorkspaceCommands: Bool {
        !isQuickOpenPresented && welcomeFlow.setupLibraryID == nil
    }

    var canOpenSavedCommands: Bool {
        canPresentWorkspaceSheet && welcomeFlow.tour == nil
    }

    /// SwiftUI can queue one sheet behind another. Don't let a shortcut run
    /// later, when that sheet closes. Views with their own sheets are covered
    /// by the window check when the action fires.
    var canPresentWorkspaceSheet: Bool {
        canUseWorkspaceCommands && !showsGettingStarted && !showsSampleQuestion &&
            creation == nil && !organizingItem && collectDraft == nil && choosingLibraryFor == nil && newNotePermit == nil &&
            !showsVaultImport && !showsBearImport && !showsKeyboardHelp && !showsTagBrowser && !isDocumentChangesPresented &&
            linkSheet == nil && activeSTLPreview == nil && exclusionsEditorLibrary == nil &&
            sharingEditorLibrary == nil && noteDrafts.launchNotice == nil && documentReview.comparison == nil &&
            libraryPendingRemoval == nil && renamingLibrary == nil
    }

    func presentWorkspaceSheet(_ flag: ReferenceWritableKeyPath<AppStore, Bool>) {
        guard canPresentWorkspaceSheet, itemReaderWindow?.attachedSheet == nil else { return }
        self[keyPath: flag] = true
    }

    func manageSavedCommands() {
        guard canOpenSavedCommands, itemReaderWindow?.attachedSheet == nil else { return }
        savedCommandRequest = .manage
        isQuickOpenPresented = true
    }

    /// Only the main reader has the selection a command starts from. Settings
    /// and other windows can be in front while this menu is available.
    @discardableResult
    func runSavedCommand(_ id: UUID, shortcut: SavedCommandShortcut? = nil, event: NSEvent? = nil) -> Bool {
        guard canOpenSavedCommands, let window = itemReaderWindow, window.isKeyWindow, window.attachedSheet == nil,
              let command = savedCommands.commands.first(where: { $0.id == id }) else { return false }
        // A native menu can still hold the old button after a shortcut changes.
        if let shortcut, command.shortcut != shortcut { return false }
        if let event, event.type == .keyDown {
            guard !event.isARepeat else { return false }
            if !event.modifierFlags.isDisjoint(with: [.control, .command]),
               savedCommands.command(for: event)?.id != id { return false }
        }
        if command.input == .reading, canStartReadingSetup {
            startReadingSetup(command)
            return true
        }
        savedCommandRequest = .run(id)
        isQuickOpenPresented = true
        return true
    }

    func takeSavedCommandRequest() -> SavedCommandRequest? {
        defer { savedCommandRequest = nil }
        return savedCommandRequest
    }

    @discardableResult
    func startReadingAfterQuickOpen() -> Task<Bool, Never>? {
        guard !isQuickOpenPresented, let command = readingAfterQuickOpen else { return nil }
        readingAfterQuickOpen = nil
        guard canStartReadingSetup else { return nil }
        return startReadingSetup(command)
    }

    /// Why a command can't run yet, or nil when it can. Capture makes the
    /// final decision with the live editor and library access.
    func savedCommandHint(for command: SavedCommand, hasSelection: Bool) -> String? {
        if let issue = command.runIssue { return issue }
        switch command.input {
        case .dictation: return nil
        case .selection: return hasSelection ? nil : "Select text in a note first."
        case .note, .feedback:
            guard let document = loadedDocument, document.id == currentDocumentID, document.format == .markdown,
                  noteDrafts.active == nil, !isPresentingWhatsNew, !researchCoversReader,
                  !offlineLibraryIDs.contains(document.id.libraryID) else { return "Open a Markdown note first." }
            return nil
        case .reading:
            if canStartReadingSetup { return nil }
            if currentDocumentID == nil || loadedDocument?.format != .markdown { return "Open a Markdown note first." }
            if isDistractionFree { return "Leave Focus to start a reading session." }
            if sourceEditor.paneState?.conflict != nil { return "Review conflicting changes before starting a reading session." }
            return "A reading session can’t start here right now."
        }
    }

    /// Uses the same access checks as a run, so excluded, offline and private
    /// text never appears while editing. The editor shows a placeholder for nil.
    func savedCommandPreview(_ input: SavedCommandInput) -> String? {
        switch input {
        case .selection: try? QuickOpenTextInput.capture(.selection, in: self).text
        case .note: try? QuickOpenTextInput.capture(.note, in: self).text
        case .dictation, .feedback, .reading: nil
        }
    }
}

struct SavedCommandsMenu: View {
    let store: AppStore
    let openReader: () -> Void

    var body: some View {
        let assigned = store.savedCommands.commands.filter { $0.shortcut != nil }
            .sorted { ($0.shortcut?.rawValue ?? "") < ($1.shortcut?.rawValue ?? "") }
        Menu("Saved Commands") {
            Group {
                Button("Manage Saved Commands…") {
                    guard !QuickOpenSheet.repeatingKey else { return }
                    openReader()
                    store.manageSavedCommands()
                }
                if !assigned.isEmpty { Divider() }
                ForEach(assigned) { command in
                    if let shortcut = command.shortcut {
                        Button(command.name) {
                            guard !QuickOpenSheet.repeatingKey else { return }
                            if !store.runSavedCommand(command.id, shortcut: shortcut, event: NSApp.currentEvent) { NSSound.beep() }
                        }
                        .keyboardShortcut(store.isQuickOpenPresented ? nil : KeyboardShortcut(shortcut.key, modifiers: shortcut.modifiers))
                    }
                }
            }
            .disabled(!store.canOpenSavedCommands)
        }
    }
}
