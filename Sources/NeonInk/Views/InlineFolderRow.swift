import Accessibility
import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

extension AppStore {
    var missingFolderParent: FolderCreationDraft? {
        guard let draft = creation else { return nil }
        if library(for: draft.library.id) == nil { return draft }
        guard !draft.directory.isEmpty else { return nil }
        return latestSnapshotsByLibrary[draft.library.id]?.folders.contains(draft.directory) == true ? nil : draft
    }

    func editingUnder(_ id: UUID, path: String) -> Bool {
        guard let creation, creation.library.id == id else { return false }
        return path.isEmpty || creation.directory == path || creation.directory.utf8.starts(with: (path + "/").utf8)
    }
}

struct FolderParentPicker: ViewModifier {
    @Bindable var store: AppStore
    @State private var selected: UUID?
    @State private var confirmed: (LibraryCreation, UUID)?

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { store.choosingLibraryFor != nil },
            set: { if !$0 { store.choosingLibraryFor = nil } }
        ), onDismiss: {
            if let (kind, library) = confirmed { store.beginCreation(kind, at: .library(library)) }
            confirmed = nil
            selected = nil
        }) {
            VStack(alignment: .leading, spacing: 12) {
                Text(store.choosingLibraryFor == .note ? "Choose a Library for Your Note" : "Choose a Library for Your Folder").font(.headline)
                List(store.creationLibraries, selection: $selected) { library in
                    Label(store.libraryLabel(for: library.id), systemImage: "folder")
                }.frame(width: 320, height: 180)
                HStack {
                    Spacer()
                    Button("Cancel") { store.choosingLibraryFor = nil }.keyboardShortcut(.cancelAction)
                    Button(store.choosingLibraryFor == .note ? "Create Note" : "Continue") {
                        guard let selected, let kind = store.choosingLibraryFor else { return }
                        confirmed = (kind, selected)
                        store.choosingLibraryFor = nil
                    }
                    .disabled(!store.creationLibraries.contains { $0.id == selected })
                    .keyboardShortcut(.defaultAction)
                }
            }.padding(20)
        }
    }
}

struct UnavailableFolderParent: View {
    let store: AppStore

    var body: some View {
        if let draft = store.missingFolderParent {
            VStack(alignment: .leading) {
                Text("Can’t find the parent for “\(draft.name)”.").textSelection(.enabled)
                Button("Cancel New Folder") { store.cancelFolderCreation() }
                    .disabled(draft.submitting).keyboardShortcut(.cancelAction)
            }.padding(10)
        }
    }
}

struct FolderPlus: View {
    let store: AppStore
    let destination: SidebarSelection
    let parent: String

    var body: some View {
        Button { store.beginCreation(.folder, at: destination) } label: {
            Image(systemName: "folder.badge.plus").frame(width: 21, height: 22)
        }
        .buttonStyle(.plain)
        .foregroundStyle(store.activeColors.accent.swiftUIColor)
        .help("New Folder in \(parent)")
        .accessibilityLabel("New Folder in \(parent)")
        .disabled(store.creation != nil || store.organizingItem || destination.libraryID.map(store.offlineLibraryIDs.contains) == true)
    }
}

struct InlineFolderRow: View {
    let store: AppStore
    let libraryID: UUID
    let path: String
    let depth: Int
    var body: some View {
        if let draft = store.creation, draft.library.id == libraryID, draft.directory == path {
            FolderNameEditor(store: store, draft: draft, depth: depth).id(draft.id)
        }
    }
}

private struct FolderNameEditor: View {
    let store: AppStore
    @Bindable var draft: FolderCreationDraft
    let depth: Int
    @State private var focusRequest = 0

    var body: some View {
        let path = draft.directory
        let libraryID = draft.library.id
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "folder").foregroundStyle(store.activeColors.accent.swiftUIColor).accessibilityHidden(true)
                FolderNameField(store: store, draft: draft, focusRequest: focusRequest, submit: { submit(draft) })
                    .accessibilityLabel("New folder in \(path.isEmpty ? store.libraryLabel(for: libraryID) : path)")
                Button { submit(draft) } label: { Image(systemName: "checkmark.circle.fill").foregroundStyle(store.activeColors.accent.swiftUIColor) }
                    .disabled(draft.folderNameError != nil).help("Create Folder").accessibilityLabel("Create Folder")
                Button { store.cancelFolderCreation() } label: { Image(systemName: "xmark.circle").foregroundStyle(store.activeColors.mutedText.swiftUIColor) }
                    .help("Cancel").accessibilityLabel("Cancel New Folder")
            }.buttonStyle(.plain)
            if let error = draft.error {
                Text(error).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: draft.error) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
        .disabled(draft.submitting)
        .padding(.leading, min(CGFloat(depth) * 14 + 30, 84))
        .padding(.vertical, 3)
    }

    private func submit(_ draft: FolderCreationDraft) {
        Task {
            guard store.creation === draft else { return }
            await store.submitCreation()
            if store.creation === draft { focusRequest += 1 }
        }
    }
}

/// SwiftUI can restore the first library's focus while revealing the sidebar.
/// Wait until the field is in its window and the current layout pass has ended.
private struct FolderNameField: NSViewRepresentable {
    let store: AppStore
    let draft: FolderCreationDraft
    let focusRequest: Int
    let submit: () -> Void

    final class Field: NSTextField, NSTextFieldDelegate {
        var owner: FolderNameField?
        var focusedRequest: Int?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            requestFocus()
        }

        func requestFocus() {
            guard let window, let owner, focusedRequest != owner.focusRequest else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, let owner = self.owner,
                      owner.store.creation === owner.draft, !owner.draft.submitting,
                      focusedRequest != owner.focusRequest, window.makeFirstResponder(self) else { return }
                focusedRequest = owner.focusRequest
                selectText(nil)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let owner, owner.store.creation === owner.draft else { return }
            owner.draft.name = stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let owner, owner.store.creation === owner.draft, !owner.draft.submitting, !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.cancelOperation(_:)):
                owner.store.cancelFolderCreation()
            case #selector(NSResponder.insertNewline(_:)):
                owner.draft.name = stringValue
                owner.submit()
            default:
                return false
            }
            return true
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.delegate = field
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.placeholderString = "Folder name"
        field.stringValue = draft.name
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.owner = self
        field.isEnabled = !draft.submitting
        if field.currentEditor() == nil, field.stringValue != draft.name { field.stringValue = draft.name }
        field.requestFocus()
    }

    static func dismantleNSView(_ field: Field, coordinator: ()) {
        field.owner = nil
        field.delegate = nil
    }
}
